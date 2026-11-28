// -*- mode:C++; tab-width:8; c-basic-offset:2; indent-tabs-mode:nil -*-
// vim: ts=8 sw=2 sts=2 expandtab

/*
 * Ceph - scalable distributed file system
 *
 * Copyright (C) 2026 IBM
 *
 * This is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License version 2.1, as published by the Free Software
 * Foundation.  See file COPYING.
 *
 */

/*
 * Confirmation tool for the pool migration "accept internal ops only from
 * OSDs" fix.  It is NOT part of the fix; it exists to show, against a real
 * vstart cluster, that the OSD-only ops the pool migration source PG sends can
 * be reached by a client, and that the fix refuses them.
 *
 * The public librados API deliberately will not build these ops: it cannot set
 * the COPY_FROM pool migration flags and it cannot aim a write at a clone.  A
 * modified client can, by driving the Objecter directly the same way the
 * migration source PG does.  This tool is that modified client.
 *
 * It does two things:
 *   1. Benign setup over ordinary librados: make a pool with a snapshotted
 *      object so it has a real clone, and read the snapset to learn the exact
 *      clone id.
 *   2. Over a second, raw MonClient/Messenger/Objecter connection (as
 *      RadosClient::connect() builds one), send one COPY_FROM carrying
 *      CEPH_OSD_COPY_FROM_FLAG_POOL_MIGRATION aimed at that clone.  On an
 *      unfixed OSD this reaches the ceph_assert(is_migration_target()) in
 *      process_copy_chunk() and the primary aborts; on a fixed OSD it is
 *      refused with -EPERM.
 *
 * With --claim-osd the raw messenger announces itself as an OSD in the msgr2
 * handshake while still authenticating with the client's own key.  It answers
 * whether m->get_source().is_osd() can be spoofed, i.e. whether the fix must
 * key off the cephx-authenticated session name instead.
 *
 * Exit status:
 *   0  the op was refused (-EPERM): the fix is working
 *   1  usage / setup error
 *   2  the op was NOT refused (got through, or the OSD died): bug reachable
 *
 * Run it against a cluster the CEPH_CONF / -c conf points at, with a client
 * key that has write access to the test pool, e.g.
 *   ceph_test_pool_migration_client_ops -c build/ceph.conf --pool testpool
 */

#include <chrono>
#include <iostream>
#include <string>

#include <boost/asio/io_context.hpp>

#include "common/ceph_argparse.h"
#include "common/Cond.h"
#include "common/errno.h"
#include "common/async/context_pool.h"
#include "global/global_init.h"
#include "global/global_context.h"
#include "include/rados/librados.hpp"
#include "include/rados/rados_types.hpp"
#include "include/rados.h"
#include "mon/MonClient.h"
#include "msg/Messenger.h"
#include "osdc/Objecter.h"

using std::cerr;
using std::cout;
using std::string;

namespace {

const string kObject = "pm_victim_obj";

struct Options {
  string pool = "pm_client_ops_test";
  bool claim_osd = false;
  double timeout = 30.0;
};

void usage(const char *prog)
{
  cerr << "usage: " << prog << " [--pool <name>] [--claim-osd]"
       << " [--timeout <secs>] [ceph options]\n"
       << "  --pool       pool to use (created if absent); default "
       << "pm_client_ops_test\n"
       << "  --claim-osd  announce as an OSD in the msgr2 handshake while\n"
       << "               authenticating with the client key (spoof test)\n"
       << "  --timeout    seconds to wait for the op reply; default 30\n";
}

// Benign setup over ordinary librados: a pool with one snapshotted object, so
// the head has a real clone.  Returns the pool id and fills *clone_id with the
// id of the clone, read back from the object's snapset.
int setup_cloned_object(const Options &o, int64_t *pool_id, uint64_t *clone_id)
{
  librados::Rados rados;
  int r = rados.init_with_context(g_ceph_context);
  if (r < 0) {
    cerr << "rados.init_with_context: " << cpp_strerror(r) << "\n";
    return r;
  }
  r = rados.connect();
  if (r < 0) {
    cerr << "rados.connect: " << cpp_strerror(r) << "\n";
    return r;
  }
  auto disconnect = [&rados] { rados.shutdown(); };

  r = rados.pool_create(o.pool.c_str());
  if (r < 0 && r != -EEXIST) {
    cerr << "pool_create(" << o.pool << "): " << cpp_strerror(r) << "\n";
    disconnect();
    return r;
  }

  librados::IoCtx io;
  r = rados.ioctx_create(o.pool.c_str(), io);
  if (r < 0) {
    cerr << "ioctx_create(" << o.pool << "): " << cpp_strerror(r) << "\n";
    disconnect();
    return r;
  }
  *pool_id = io.get_id();

  // Head object, then a self-managed snap, then overwrite: the overwrite
  // leaves a clone holding the pre-overwrite data.
  {
    bufferlist bl;
    bl.append(string(4096, 'a'));
    r = io.write_full(kObject, bl);
    if (r < 0) {
      cerr << "write_full: " << cpp_strerror(r) << "\n";
      disconnect();
      return r;
    }
  }

  uint64_t snap_id = 0;
  r = io.selfmanaged_snap_create(&snap_id);
  if (r < 0) {
    cerr << "selfmanaged_snap_create: " << cpp_strerror(r) << "\n";
    disconnect();
    return r;
  }

  {
    std::vector<uint64_t> snaps = {snap_id};
    r = io.selfmanaged_snap_set_write_ctx(snap_id, snaps);
    if (r < 0) {
      cerr << "selfmanaged_snap_set_write_ctx: " << cpp_strerror(r) << "\n";
      disconnect();
      return r;
    }
    bufferlist bl;
    bl.append(string(4096, 'b'));
    r = io.write_full(kObject, bl);
    if (r < 0) {
      cerr << "write_full (clone-making): " << cpp_strerror(r) << "\n";
      disconnect();
      return r;
    }
  }

  librados::snap_set_t ss;
  r = io.list_snaps(kObject, &ss);
  if (r < 0) {
    cerr << "list_snaps: " << cpp_strerror(r) << "\n";
    disconnect();
    return r;
  }
  for (const auto &ci : ss.clones) {
    if (ci.cloneid != librados::SNAP_HEAD) {
      *clone_id = ci.cloneid;
      break;
    }
  }
  disconnect();

  if (*clone_id == 0) {
    cerr << "no clone found in snapset after snap+overwrite\n";
    return -ENOENT;
  }
  return 0;
}

// Result of the malicious op.
enum class OpResult { refused_eperm, got_through, osd_down_or_timeout };

// A raw client connection like RadosClient::connect() builds, used only to
// send the one malicious COPY_FROM.
class RawClient : public Dispatcher {
public:
  explicit RawClient(bool claim_osd)
    : Dispatcher(g_ceph_context), claim_osd(claim_osd),
      monc(g_ceph_context, poolctx) {}

  int connect()
  {
    poolctx.start(2);
    int r = monc.build_initial_monmap();
    if (r < 0) {
      cerr << "build_initial_monmap: " << cpp_strerror(r) << "\n";
      return r;
    }
    messenger.reset(Messenger::create_client_messenger(g_ceph_context, "raw"));
    if (!messenger) {
      return -ENOMEM;
    }
    messenger->set_default_policy(
      Messenger::Policy::lossy_client(CEPH_FEATURE_OSDREPLYMUX));

    objecter.reset(new Objecter(g_ceph_context, messenger.get(), &monc, poolctx));
    objecter->set_balanced_budget();

    monc.set_messenger(messenger.get());
    objecter->init();
    messenger->add_dispatcher_tail(objecter.get());
    messenger->add_dispatcher_tail(this);
    messenger->start();

    monc.set_want_keys(CEPH_ENTITY_TYPE_MON | CEPH_ENTITY_TYPE_OSD);
    r = monc.init();
    if (r < 0) {
      cerr << "monc.init: " << cpp_strerror(r) << "\n";
      return r;
    }
    r = monc.authenticate(g_ceph_context->_conf.get_val<std::chrono::seconds>(
                            "client_mount_timeout").count());
    if (r < 0) {
      cerr << "monc.authenticate: " << cpp_strerror(r) << "\n";
      return r;
    }

    // This is the spoof: the cephx identity stays the client's (whatever the
    // keyring authenticated as), but the messenger announces this name in the
    // msgr2 handshake, and that is what ends up in m->get_source().
    if (claim_osd) {
      messenger->set_myname(entity_name_t::OSD(monc.get_global_id()));
      cout << "announcing as " << messenger->get_myname()
           << " (cephx identity unchanged)\n";
    } else {
      messenger->set_myname(entity_name_t::CLIENT(monc.get_global_id()));
    }

    objecter->set_client_incarnation(0);
    objecter->start();
    objecter->wait_for_osd_map();
    return 0;
  }

  void shutdown()
  {
    if (objecter && objecter->initialized) {
      objecter->shutdown();
    }
    if (messenger) {
      messenger->shutdown();
      messenger->wait();
    }
    monc.shutdown();
    poolctx.finish();
  }

  // Send the COPY_FROM that only the migration source PG is supposed to send:
  // aimed at the clone, carrying the pool migration flag, exactly as
  // PrimaryLogPG's migration copy does.
  OpResult send_migration_copy_from(int64_t pool_id, uint64_t clone_id,
                                    double timeout)
  {
    object_t oid(kObject);
    object_locator_t oloc(pool_id);

    ObjectOperation op;
    // src is the same clone in the same pool; src snapid is the clone id.
    op.copy_from(oid, snapid_t(clone_id), oloc, 0 /*src_version*/,
                 CEPH_OSD_COPY_FROM_FLAG_POOL_MIGRATION |
                 CEPH_OSD_COPY_FROM_FLAG_MAP_SNAP_CLONE,
                 0 /*src_fadvise_flags*/);

    C_SaferCond cond;
    Objecter::Op *o = objecter->prepare_mutate_op(
      oid, oloc, op, SnapContext(), ceph::real_clock::now(),
      CEPH_OSD_FLAG_MAP_SNAP_CLONE, &cond);
    // Aim the write at the clone, as the migration copy does.
    o->snapid = snapid_t(clone_id);

    ceph_tid_t tid = 0;
    objecter->op_submit(o, &tid);

    // C_SaferCond::wait_for() returns a positive ETIMEDOUT on timeout and the
    // op's result (0 or a negative errno) otherwise.
    int r = cond.wait_for(timeout);
    if (r == ETIMEDOUT) {
      // No reply in time.  On the unfixed OSD the primary aborts on the
      // assert, so the op never gets answered: treat as the bug firing.  The
      // caller confirms separately whether the daemon is down.
      cout << "no reply within " << timeout << "s (op tid " << tid << ")\n";
      return OpResult::osd_down_or_timeout;
    }
    cout << "op reply: " << cpp_strerror(r) << " (" << r << ")\n";
    if (r == -EPERM) {
      return OpResult::refused_eperm;
    }
    return OpResult::got_through;
  }

  // Dispatcher: let the Objecter handle everything; we dispatch nothing.
  bool ms_dispatch(Message *m) override { return false; }
  bool ms_handle_reset(Connection *) override { return false; }
  void ms_handle_remote_reset(Connection *) override {}
  bool ms_handle_refused(Connection *) override { return false; }

private:
  bool claim_osd;
  ceph::async::io_context_pool poolctx;
  MonClient monc;
  std::unique_ptr<Messenger> messenger;
  std::unique_ptr<Objecter> objecter;
};

}  // namespace

int main(int argc, const char **argv)
{
  auto args = argv_to_vec(argc, argv);
  Options opts;

  for (auto i = args.begin(); i != args.end();) {
    string val;
    if (ceph_argparse_witharg(args, i, &val, "--pool", (char *)nullptr)) {
      opts.pool = val;
    } else if (ceph_argparse_flag(args, i, "--claim-osd", (char *)nullptr)) {
      opts.claim_osd = true;
    } else if (ceph_argparse_witharg(args, i, &val, "--timeout",
                                     (char *)nullptr)) {
      opts.timeout = atof(val.c_str());
    } else if (ceph_argparse_flag(args, i, "-h", "--help", (char *)nullptr)) {
      usage(argv[0]);
      return 1;
    } else {
      ++i;
    }
  }

  auto cct = global_init(nullptr, args, CEPH_ENTITY_TYPE_CLIENT,
                         CODE_ENVIRONMENT_UTILITY, 0);
  common_init_finish(g_ceph_context);

  int64_t pool_id = -1;
  uint64_t clone_id = 0;
  int r = setup_cloned_object(opts, &pool_id, &clone_id);
  if (r < 0) {
    cerr << "setup failed: " << cpp_strerror(r) << "\n";
    return 1;
  }
  cout << "pool " << opts.pool << " id " << pool_id
       << ", object " << kObject << " clone id " << clone_id << "\n";

  RawClient client(opts.claim_osd);
  r = client.connect();
  if (r < 0) {
    cerr << "raw client connect failed: " << cpp_strerror(r) << "\n";
    return 1;
  }

  cout << "sending migration COPY_FROM aimed at the clone"
       << (opts.claim_osd ? " (announcing as OSD)" : "") << "...\n";
  OpResult res = client.send_migration_copy_from(pool_id, clone_id,
                                                 opts.timeout);
  client.shutdown();

  switch (res) {
    case OpResult::refused_eperm:
      cout << "RESULT: refused with -EPERM; the OSD-only restriction held\n";
      return 0;
    case OpResult::got_through:
      cout << "RESULT: op was accepted; the OSD-only restriction did NOT"
           << " stop it\n";
      return 2;
    case OpResult::osd_down_or_timeout:
      cout << "RESULT: no reply (likely the primary OSD asserted); check the"
           << " OSD log and up-status\n";
      return 2;
  }
  return 1;
}
