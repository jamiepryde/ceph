#!/usr/bin/env bash
#
# Pool migration: commands and code that pick the wrong pool in a migration
# chain (the family of trackers 84269 and 84378).
#
# After 'ceph osd pool migrate X', the old pool id is the stub '.migrate-N' and
# the name X belongs to the new pool (the tip). Stored ids (RBD headers, MDSMap,
# file layouts, schedules) keep the stub's id, while a lookup by name, and the
# id of an IoCtx opened by name, give the tip's id. I/O is routed correctly by
# the Objecter; the checks below look at everything else.
#
# One vstart cluster (1 mon, 1 mgr, 3 OSDs, 2 MDS). Every pool is set up before
# the migrations, then migrated to completion, then checked. Each check prints
#   RESULT <id>: ISSUE  the wrong pool was used (the bug is shown)
#   RESULT <id>: OK     the right pool was used
#   RESULT <id>: INCONCLUSIVE / INFO
# and the summary lists them all. The same script runs on a build with and
# without the fixes.
#
# Check ids:
#   R1  rbd snap unprotect / rbd children miss v1 clones of a migrated parent pool
#   R2  v2 clone detach after the child's pool migrates leaves a ghost child
#   R3  rbd group snap rm / group image remove after the group's pool migrates
#   R4  names rbd-mirror maps across clusters (parent pool, data pool)
#   C5  CephFS layouts by pool name (xattr, ceph_open_layout, subvolume --pool_layout)
#   C6  fs rm_data_pool / add_data_pool by name
#   C7  statfs (df) of a single-data-pool file system
#   C8  client and MDS full checks
#   R9  rbd_support schedules: stub listed as an rbd pool, schedule keyed by stub id
#   R10 rbd mirror pool enable with a same-pool clone parent
#   R11 rbd migration prepare of a parent that has clones
#   R12 rbd trash purge --threshold with a migrated data pool
#   C13 mon pool-snapshot guards for CephFS pools
#   C14 librados pool_is_in_selfmanaged_snaps_mode (rados cppool)
#   C15 cephfs-data-scan with the data pool named
#   C16 libcephfs file pool name, replication and extent OSDs
#   M17 osd pool rename of a stub
#   T84378 rbd info data_pool / parent, rbd children of v2 clones
#   T84269 fs ls, fs status, fs volume info, fs volume rename / rm
#   L*  display only (INFO): osd pool ls detail ids, rados df, .migrate-N reuse
# Not covered: the dashboard and prometheus (not started on the shared host),
# rbd-mirror across two clusters (R4 checks the names it would use), and fs
# new's empty-metadata-pool check during a running migration.
#
# Run it from anywhere; BUILD (default <source>/build, a build with vstart) and
# SRC (default the source tree this script is in) can be set. It needs gcc and
# libcephfs from the build for the helper test-wrongpool-cephfs.c next to it.
# It uses src/vstart.sh and src/stop.sh, and stop.sh stops every ceph daemon
# owned by this user (and runs sudo commands), so use a test machine. Set
# CEPH_CONF if /etc/ceph/ceph.conf names a real cluster.

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=${SRC:-$(cd "$HERE/../../.." && pwd)}
BUILD=${BUILD:-$SRC/build}
DEST=$BUILD/wp-$(date +%Y%m%d-%H%M%S)
CONF=$DEST/ceph.conf
export CEPH_DEV=1
export PYTHONPATH="$BUILD/lib/cython_modules/lib.3:$SRC/src/pybind${PYTHONPATH:+:$PYTHONPATH}"
export LD_LIBRARY_PATH="$BUILD/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

cd "$BUILD" || exit 1

note(){ printf '\n=== %s\n' "$*"; }
quiet(){ grep -v 'dangerous and experimental' >&2; }
ceph(){ timeout 120 "$BUILD/bin/ceph" -c "$CONF" "$@" 2> >(quiet); }
rbd(){ timeout 180 "$BUILD/bin/rbd" -c "$CONF" "$@" 2> >(quiet); }
rados(){ timeout 180 "$BUILD/bin/rados" -c "$CONF" "$@" 2> >(quiet); }
WP=$DEST/test-wrongpool-cephfs
wp(){ local fs=$1; shift; timeout 60 "$WP" "$CONF" "$fs" "$@" 2> >(quiet); }
pools_json(){ ceph osd pool ls detail --show-all -f json; }
pyj(){ python3 -c "import sys, json; d = json.load(sys.stdin); $1"; }
pid(){ pools_json | pyj "print([x['pool_id'] for x in d if x['pool_name'] == '$1'][0])"; }
# the stub whose migration_target is pool $1 (the last one, for a chain)
stub_of(){ local t; t=$(pid "$1"); pools_json | pyj "
s = [x['pool_name'] for x in d if x.get('migration_target') == $t]
print(s[-1] if s else '')"; }
migrating(){ pools_json | pyj "
p = [x for x in d if x['pool_name'] == '$1']
sys.exit(0 if p and 'migration_src' in p[-1] else 1)"; }
pool_flags(){ pools_json | pyj "
p = [x for x in d if x['pool_name'] == '$1']
print(p[-1].get('flags_names', '') if p else '')"; }
is_full(){ pool_flags "$1" | tr , '\n' | grep -qx full; }
not_full(){ ! is_full "$1"; }
all_clean(){ ceph pg ls -f json | pyj "
s = [p['state'] for p in d['pg_stats']]
sys.exit(0 if s and all(x == 'active+clean' for x in s) else 1)"; }
wait_for(){ # tries cmd...
    local tries=$1; shift
    while [ "$tries" -gt 0 ]; do "$@" && return 0; sleep 2; tries=$((tries-1)); done
    return 1
}
# migrate pool $1 to completion; extra args go to the migrate command
migrate_wait(){
    local p=$1; shift
    if ! ceph osd pool migrate "$p" --pool_type replicated --size "${MIG_SIZE:-2}" --pg_num 4 "$@" \
            --yes-i-really-mean-it >/dev/null; then
        echo "  migrate of $p FAILED" >&2; return 1
    fi
    done_mig(){ ! migrating "$1"; }
    if ! wait_for 150 done_mig "$p"; then
        echo "  migration of $p did not finish" >&2; return 1
    fi
    echo "  migrated $p: stub $(stub_of "$p") (id $(pid "$(stub_of "$p")")), new $p id $(pid "$p")"
}
mkpool(){ ceph osd pool create "$1" 4 4 replicated --autoscale-mode off >/dev/null 2>&1; }
mkrbdpool(){ mkpool "$1" && rbd pool init "$1"; }

declare -A RES DESC
ORDER=()
result(){ # id verdict text...
    local id=$1 v=$2; shift 2
    RES[$id]=$v; DESC[$id]="$*"; ORDER+=("$id")
    echo "  RESULT $id: $v - $*"
}

if pgrep -u "$(id -u)" -x 'ceph-(mon|osd|mgr|mds)' >/dev/null; then
    echo "ceph daemons of this user are already running; not starting" >&2
    exit 1
fi
mkdir -p "$DEST/data"
note "build $(git -C "$SRC" log --oneline -1)"
if ! gcc -D_FILE_OFFSET_BITS=64 -o "$WP" "$HERE/test-wrongpool-cephfs.c" -L"$BUILD/lib" -lcephfs; then
    echo "cannot build the libcephfs helper" >&2; exit 1
fi

note "starting a cluster under $DEST"
if ! MON=1 MGR=1 OSD=3 MDS=2 FS=0 RGW=0 NFS=0 VSTART_DEST="$DEST" \
        "$SRC/src/vstart.sh" -n -d -x -l --without-dashboard > "$DEST/vstart.log" 2>&1; then
    echo "vstart failed; see $DEST/vstart.log" >&2
    exit 1
fi
trap 'VSTART_DEST="$DEST" "$SRC/src/stop.sh" >/dev/null 2>&1' EXIT
up3(){ [ "$(ceph osd stat -f json | pyj 'print(d.get("num_up_osds", 0))')" -ge 3 ]; }
wait_for 60 up3 || { echo "OSDs did not come up" >&2; exit 1; }
ceph config set global enable_experimental_unrecoverable_data_corrupting_features poolmigration
ceph osd set-require-min-compat-client vampire --yes-i-really-mean-it >/dev/null 2>&1 \
    || ceph osd set-require-min-compat-client vampire
ceph osd pool set noautoscale >/dev/null 2>&1
ceph config set global osd_pool_default_size 2
ceph config set global osd_pool_default_min_size 1
ceph config set global osd_pool_default_pg_num 4
ceph config set global osd_pool_default_pgp_num 4
ceph config set global mon_max_pg_per_osd 1000
ceph config set mgr mgr/rbd_support/log_level debug >/dev/null 2>&1
ceph fs flag set enable_multiple true --yes-i-really-mean-it

# ---------------------------------------------------------------- setup
note "setup: RBD pools and images"
for p in r1p r1c r2p r2c r3g r9 r9m r10 r10c r11 r12 r12c r12d r12e s14 s14c s14copy; do
    mkrbdpool "$p" || { echo "pool $p failed" >&2; exit 1; }
done
# R1: v1 clone, parent pool to be migrated
rbd create --size 8 r1p/par
rbd bench --io-type write --io-size 64K --io-total 8M --io-pattern seq r1p/par >/dev/null
rbd snap create r1p/par@s >/dev/null
rbd snap protect r1p/par@s
rbd clone --rbd_default_clone_format 1 r1p/par@s r1c/ch
R1_CHILD_MD5=$(rbd export r1c/ch - 2>/dev/null | md5sum | cut -d' ' -f1)
echo "  R1 before: children of r1p/par@s: $(rbd children r1p/par@s | tr '\n' ' ')"
# R2: v2 clones, child pool to be migrated
rbd create --size 8 r2p/par
rbd bench --io-type write --io-size 64K --io-total 1M r2p/par >/dev/null
rbd snap create r2p/par@s >/dev/null
rbd clone --rbd_default_clone_format 2 r2p/par@s r2c/ch
rbd clone --rbd_default_clone_format 2 r2p/par@s r2c/ch2
echo "  R2 before: children of r2p/par@s: $(rbd children r2p/par@s | tr '\n' ' ')"
# R3: group with a group snapshot
rbd create --size 8 r3g/gi
rbd group create r3g/g
rbd group image add r3g/g r3g/gi
rbd group snap create r3g/g@gs
echo "  R3 before: snaps of r3g/gi: $(rbd snap ls --all r3g/gi --format json | pyj "print(len(d))")"
# R9: a trash purge schedule on r9; snapshot mirroring on r9m
rbd trash purge schedule add --pool r9 1d
rbd mirror pool enable r9m image >/dev/null
rbd create --size 8 r9m/mi
rbd mirror image enable r9m/mi snapshot >/dev/null
R9_IMAGE_ID=$(rbd info r9m/mi --format json | pyj "print(d['id'])")
# R10: journaling clone and parent in one pool (the clone sorts first), and a control pool
for p in r10 r10c; do
    rbd create --size 8 --image-feature layering,exclusive-lock,journaling "$p/z-par"
    rbd snap create "$p/z-par@s" >/dev/null
    rbd clone --rbd_default_clone_format 2 --image-feature layering,exclusive-lock,journaling \
        "$p/z-par@s" "$p/a-ch"
done
# R11: parent with a clone in one pool; live migration works before the pool migration
rbd create --size 8 r11/par
rbd snap create r11/par@s >/dev/null
rbd clone --rbd_default_clone_format 2 r11/par@s r11/ch
if rbd migration prepare r11/par r11/par2 >/dev/null 2>&1 && rbd migration abort r11/par2 >/dev/null 2>&1; then
    echo "  R11 before: rbd migration prepare + abort of r11/par: ok"
else
    echo "  R11 before: rbd migration prepare + abort of r11/par FAILED (control)"
fi
# R12: trashed images whose data pools are r12d (migrated) and r12e (not); 84378 data_pool
rbd create --size 8 --data-pool r12d r12/ti
rbd create --size 8 --data-pool r12e r12c/tc
rbd create --size 8 --data-pool r12d r12/di
for i in r12/ti r12c/tc r12/di; do rbd bench --io-type write --io-size 64K --io-total 4M "$i" >/dev/null; done
rbd trash mv r12/ti
rbd trash mv r12c/tc
# C14: selfmanaged snaps on s14 (migrated) and s14c (control)
for p in s14 s14c; do rbd create --size 8 "$p/i"; rbd snap create "$p/i@s" >/dev/null; done

note "setup: CephFS"
ceph fs volume create pmv >/dev/null || { echo "fs volume create failed" >&2; exit 1; }
mkpool c5x; mkpool c5y
ceph fs add_data_pool pmv c5x
ceph fs add_data_pool pmv c5y
mds_up(){ ceph fs status pmv -f json | pyj "
sys.exit(0 if any(m['state'] == 'active' for m in d['mdsmap']) else 1)"; }
wait_for 60 mds_up || { echo "no active MDS for pmv" >&2; exit 1; }
wp pmv mkdir /c5old >/dev/null
wp pmv setxattr /c5old ceph.dir.layout.pool c5x
wp pmv mkdir /c5new >/dev/null
wp pmv mkdir /c8ctl >/dev/null
wp pmv setxattr /c8ctl ceph.dir.layout.pool c5y >/dev/null
wp pmv write /c8ctl/one 4096 >/dev/null
wp pmv write /c16file 4194304 >/dev/null
ceph fs subvolume create pmv sv0 --pool_layout c5x
echo "  C5 before: /c5old layout pool: $(wp pmv getxattr /c5old ceph.dir.layout.pool)"
# second file system with one data pool, for statfs and the full checks
mkpool pmsm; mkpool pmsd
ceph fs new pms pmsm pmsd --force >/dev/null
pms_up(){ ceph fs status pms -f json | pyj "
sys.exit(0 if any(m['state'] == 'active' for m in d['mdsmap']) else 1)"; }
wait_for 60 pms_up || { echo "no active MDS for pms" >&2; exit 1; }
for i in $(seq 1 20); do wp pms write "/f$i" 1048576 >/dev/null; done
echo "  C7 before: pms statfs: $(wp pms statfs)"
# C13: pools for file systems created after a migration
mkpool s13m; mkpool s13d; mkpool h13m; mkpool h13d; mkpool h13cm; mkpool h13c
ceph osd pool mksnap h13d hs >/dev/null
ceph osd pool mksnap h13c hs >/dev/null
# M17 and L3: throwaway pools
mkpool rn; mkpool ru; mkpool ru2
wait_for 90 all_clean || echo "  (PGs not all clean yet)"

# ------------------------------------------------------------ migrations
note "migrations"
for p in r1p r2c r3g r9 r9m r10 r11 r12d s14 c5x s13d h13d rn ru; do
    migrate_wait "$p" || exit 1
done
MIG_SIZE=3 migrate_wait cephfs.pmv.data || exit 1
migrate_wait pmsd || exit 1

# --------------------------------------------------------------- checks
note "T84378: rbd info parent of a clone whose parent pool was migrated"
par=$(rbd info r1c/ch --format json | pyj "print(d['parent']['pool'])" 2>/dev/null)
[ "$par" = r1p ] && result T84378-parent OK "parent pool $par" || result T84378-parent ISSUE "parent pool $par"

note "R1: v1 clone of a parent whose pool was migrated"
kids=$(rbd children r1p/par@s 2>&1 | tr '\n' ' ')
echo "  rbd children r1p/par@s: '$kids'"
if rbd snap unprotect r1p/par@s >/dev/null 2>&1; then
    echo "  rbd snap unprotect r1p/par@s: SUCCEEDED although r1c/ch is a v1 clone of it"
    rbd snap rm r1p/par@s >/dev/null 2>&1 && echo "  rbd snap rm r1p/par@s: removed"
    md5=$(rbd export r1c/ch - 2>/dev/null | md5sum | cut -d' ' -f1)
    echo "  r1c/ch md5 before $R1_CHILD_MD5, now $md5"
    [ "$md5" != "$R1_CHILD_MD5" ] && echo "  the clone lost its parent data"
    result R1 ISSUE "unprotect allowed with a v1 child; children: '$kids'"
else
    case "$kids" in
    *r1c/ch*) result R1 OK "unprotect refused, children lists r1c/ch" ;;
    *) result R1 ISSUE "unprotect refused but children misses r1c/ch: '$kids'" ;;
    esac
fi

note "R2: v2 clone removed after its pool was migrated"
rbd rm r2c/ch >/dev/null 2>&1; echo "  rbd rm r2c/ch: rc $?"
kids=$(rbd children r2p/par@s 2>&1 | tr '\n' ' '); krc=$?
echo "  rbd children r2p/par@s: '$kids'"
case "$kids" in
*r2c/ch\ *|*/ch\ *|*rror*) result R2 ISSUE "the removed clone is still attached: '$kids'" ;;
*) result R2 OK "only ch2 left: '$kids'" ;;
esac
note "T84378: rbd children names, rbd info data_pool and parent"
case "$kids" in
*.migrate-*) result T84378-children ISSUE "rbd children shows the stub: '$kids'" ;;
*r2c/ch2*) result T84378-children OK "'$kids'" ;;
*) result T84378-children INCONCLUSIVE "'$kids'" ;;
esac
dp=$(rbd info r12/di --format json | pyj "print(d.get('data_pool', ''))")
[ "$dp" = r12d ] && result T84378-data_pool OK "data_pool $dp" || result T84378-data_pool ISSUE "data_pool $dp"

note "R3: group of a migrated pool"
rbd group snap rm r3g/g@gs >/dev/null 2>"$DEST/r3-snaprm.err"; src=$?
left=$(rbd snap ls --all r3g/gi --format json | pyj "print(len(d))")
echo "  rbd group snap rm r3g/g@gs: rc $src ($(head -c 200 "$DEST/r3-snaprm.err")); snaps left on r3g/gi: $left"
rbd group image remove r3g/g r3g/gi >/dev/null 2>"$DEST/r3-rm.err"; irc=$?
echo "  rbd group image remove r3g/g r3g/gi: rc $irc ($(head -c 200 "$DEST/r3-rm.err"))"
echo "  group image list: $(rbd group image list r3g/g 2>&1 | tr '\n' ' ')"
[ "$src" = 0 ] && [ "$left" = 0 ] && result R3-snap OK "group snap removed with its image snap" \
    || result R3-snap ISSUE "group snap rm rc $src, image snaps left $left"
[ "$irc" = 0 ] && result R3-image OK "image removed from the group" \
    || result R3-image ISSUE "group image remove rc $irc"

note "R4: pool names rbd-mirror would map to the peer cluster"
R1P_STUB_ID=$(pid "$(stub_of r1p)"); R12D_STUB_ID=$(pid "$(stub_of r12d)")
names=$(python3 - "$CONF" "$R1P_STUB_ID" "$R12D_STUB_ID" <<'EOF'
import sys, rados
c = rados.Rados(conffile=sys.argv[1]); c.connect()
out = []
for i in sys.argv[2:]:
    io = c.open_ioctx2(int(i))
    out.append("%s:%s/%s" % (i, c.pool_reverse_lookup(int(i)), io.get_pool_name()))
print(" ".join(out))
EOF
)
echo "  id:reverse_lookup/ioctx name for the clone's parent pool id and the image's data pool id: $names"
case "$names" in
*.migrate-*) result R4 ISSUE "rbd-mirror would look up '.migrate-N' on the peer: $names" ;;
*) result R4 OK "$names" ;;
esac

note "C5: CephFS layouts naming a migrated pool"
out=$(wp pmv setxattr /c5new ceph.dir.layout.pool c5x)
[ "$out" = rc=0 ] && result C5-xattr OK "setxattr layout.pool c5x: $out" || result C5-xattr ISSUE "setxattr layout.pool c5x: $out"
out=$(wp pmv open_layout /c5file c5x)
[ "$out" = rc=0 ] && result C5-open_layout OK "ceph_open_layout(c5x): $out" || result C5-open_layout ISSUE "ceph_open_layout(c5x): $out"
if out=$(ceph fs subvolume create pmv sv5 --pool_layout c5x 2>&1); then
    result C5-subvolume OK "subvolume create --pool_layout c5x"
else
    result C5-subvolume ISSUE "subvolume create --pool_layout c5x: $out"
fi
out=$(wp pmv getxattr /c5old ceph.dir.layout.pool)
case "$out" in *value=c5x) result C5-getxattr OK "$out" ;; *) result C5-getxattr ISSUE "$out" ;; esac
dp=$(ceph fs subvolume info pmv sv0 -f json | pyj "print(d['data_pool'])")
[ "$dp" = c5x ] && result C5-subvolume-info OK "data_pool $dp" || result C5-subvolume-info ISSUE "data_pool $dp"

note "C16: libcephfs file pool and placement (data pool migrated to size 3)"
info=$(wp pmv info /c16file); echo "$info" | sed 's/^/  /'
oid=$(python3 - "$CONF" <<'EOF'
import sys, cephfs
fs = cephfs.LibCephFS(conffile=sys.argv[1])
fs.conf_set('client_fs', 'pmv')
fs.mount()
print('%x.00000000' % fs.stat('/c16file').st_ino)
fs.unmount()
EOF
)
echo "  first object of /c16file: $oid"
want=$(ceph osd map cephfs.pmv.data "$oid" -f json | pyj "print(','.join(map(str, d['acting'])))")
got=$(echo "$info" | sed -n 's/^extent_osds=//p')
echo "  ceph osd map cephfs.pmv.data $oid: acting $want"
echo "$info" | grep -qx 'file_pool_name=cephfs.pmv.data (rc 0)' \
    && result C16-pool_name OK "file pool name cephfs.pmv.data" || result C16-pool_name ISSUE "$(echo "$info" | grep file_pool_name)"
echo "$info" | grep -qx 'file_replication=3' \
    && result C16-replication OK "replication 3" || result C16-replication ISSUE "$(echo "$info" | grep file_replication) (tip size 3)"
[ "$got" = "$want" ] && result C16-extent_osds OK "extent OSDs $got" || result C16-extent_osds ISSUE "extent OSDs $got, data is on $want"

note "C7: statfs of pms (one data pool, migrated)"
st=$(wp pms statfs); echo "  $st"
ceph df -f json | pyj "
for p in d['pools']:
    if p['name'] in ('pmsd',) or p['name'].startswith('.migrate-'):
        print('  ceph df', p['name'], p['id'], p['stats']['stored'])" | grep -E "pmsd|$(stub_of pmsd)"
used=$(echo "$st" | sed -n 's/.*used_kb=\([0-9]*\).*/\1/p')
[ "${used:-0}" -ge 10000 ] && result C7 OK "used ${used} KiB" || result C7 ISSUE "used ${used:-?} KiB for 20 MiB of files"

note "C8: client full check (quota on the new pmsd; control on c5y, not migrated)"
ceph osd pool set-quota pmsd max_objects 1 >/dev/null
ceph osd pool set-quota c5y max_objects 1 >/dev/null
wait_for 60 is_full pmsd; wait_for 60 is_full c5y
echo "  flags: pmsd $(pool_flags pmsd); $(stub_of pmsd) $(pool_flags "$(stub_of pmsd)"); c5y $(pool_flags c5y)"
ctl=$(timeout 40 "$WP" "$CONF" pmv write /c8ctl/new 4096 2>/dev/null | tr '\n' ' ')
mig=$(timeout 40 "$WP" "$CONF" pms write /c8new 4096 2>/dev/null | tr '\n' ' ')
echo "  write to the full c5y (control): $ctl"
echo "  write to the full pmsd through its stub id: '$mig'"
case "$mig" in
*write=-28*) result C8-client OK "ENOSPC: $mig" ;;
*) case "$ctl" in *write=-28*) result C8-client ISSUE "no ENOSPC: '$mig' (control: $ctl)" ;;
                  *) result C8-client INCONCLUSIVE "control $ctl, migrated '$mig'" ;; esac ;;
esac
ceph osd pool set-quota pmsd max_objects 0 >/dev/null
ceph osd pool set-quota c5y max_objects 0 >/dev/null
wait_for 60 not_full pmsd; wait_for 60 not_full c5y

note "C8: MDS full check (metadata pools: pmsm migrated, cephfs.pmv.meta control)"
migrate_wait pmsm || exit 1
mds_of(){ ceph fs get "$1" -f json | pyj "
print([i['name'] for i in d['mdsmap']['info'].values() if i['state'] == 'up:active'][0])"; }
MDS_PMS=$(mds_of pms); MDS_PMV=$(mds_of pmv)
mark_pms=$(grep -c 'full = 1 epoch' "$DEST/out/mds.$MDS_PMS.log")
mark_pmv=$(grep -c 'full = 1 epoch' "$DEST/out/mds.$MDS_PMV.log")
ceph osd pool set-quota pmsm max_objects 1 >/dev/null
ceph osd pool set-quota cephfs.pmv.meta max_objects 1 >/dev/null
wait_for 60 is_full pmsm; wait_for 60 is_full cephfs.pmv.meta
sleep 5
n_pms=$(( $(grep -c 'full = 1 epoch' "$DEST/out/mds.$MDS_PMS.log") - mark_pms ))
n_pmv=$(( $(grep -c 'full = 1 epoch' "$DEST/out/mds.$MDS_PMV.log") - mark_pmv ))
echo "  'full = 1' lines since the quotas: mds.$MDS_PMS (pms, migrated) $n_pms, mds.$MDS_PMV (pmv, control) $n_pmv"
ceph osd pool set-quota pmsm max_objects 0 >/dev/null
ceph osd pool set-quota cephfs.pmv.meta max_objects 0 >/dev/null
wait_for 60 not_full pmsm; wait_for 60 not_full cephfs.pmv.meta
if [ "$n_pms" -gt 0 ]; then result C8-mds OK "MDS saw the full metadata pool"
elif [ "$n_pmv" -gt 0 ]; then result C8-mds ISSUE "MDS of pms never saw its full metadata pool (control did)"
else result C8-mds INCONCLUSIVE "neither MDS logged full = 1"; fi

note "C6: fs rm_data_pool / add_data_pool by the name of a migrated pool"
out=$(ceph fs add_data_pool pmv c5x 2>&1); arc=$?
echo "  fs add_data_pool pmv c5x: rc $arc: $out"
[ "$arc" = 0 ] && result C6-add OK "$out" || result C6-add ISSUE "$out"
before=$(ceph fs get pmv -f json | pyj "print(d['mdsmap']['data_pools'])")
out=$(ceph fs rm_data_pool pmv c5x 2>&1); rrc=$?
after=$(ceph fs get pmv -f json | pyj "print(d['mdsmap']['data_pools'])")
echo "  fs rm_data_pool pmv c5x: rc $rrc: $out; data_pools $before -> $after"
if [ "$rrc" = 0 ] && [ "$before" = "$after" ]; then result C6-rm ISSUE "returned 0, nothing removed ($after)"
elif [ "$rrc" = 0 ]; then result C6-rm OK "removed: $before -> $after"
else result C6-rm INCONCLUSIVE "rc $rrc"; fi

note "R9: rbd_support schedules"
ls_pool=$(rbd trash purge schedule ls --pool r9 2>&1 | tr '\n' ' ')
ls_all=$(rbd trash purge schedule ls -R 2>&1 | tr '\n' ' ')
echo "  trash purge schedule ls --pool r9: '$ls_pool'"
echo "  trash purge schedule ls -R: '$ls_all'"
case "$ls_pool$ls_all" in
*.migrate-*) result R9-schedule ISSUE "the schedule is shown under the stub" ;;
*) case "$ls_pool" in *1d*) result R9-schedule OK "listed for r9" ;;
                       *) result R9-schedule ISSUE "not listed for r9: '$ls_pool'" ;; esac ;;
esac
mark=$(wc -l < "$DEST/out/mgr.x.log")
rbd mirror snapshot schedule add 1m
echo "  waiting 150s for the 1m mirror snapshot schedule"
sleep 150
rbd mirror snapshot schedule remove 1m
ids=$(tail -n +"$mark" "$DEST/out/mgr.x.log" | grep -o "CreateSnapshotRequests.add: [0-9]*/[^/]*/$R9_IMAGE_ID" \
      | sed 's/.*add: \([0-9]*\)\/.*/\1/' | sort -u | tr '\n' ' ')
nsnap=$(tail -n +"$mark" "$DEST/out/mgr.x.log" | grep -c "CreateSnapshotRequests.add: [0-9]*/[^/]*/$R9_IMAGE_ID")
echo "  snapshot requests for r9m/mi ($R9_IMAGE_ID): $nsnap, pool ids used: $ids"
nids=$(echo "$ids" | wc -w)
if [ "$nids" -gt 1 ]; then result R9-mirror ISSUE "the image was scheduled under pool ids $ids"
elif [ "$nids" = 1 ]; then result R9-mirror OK "one pool id ($ids), $nsnap requests"
else result R9-mirror INCONCLUSIVE "no snapshot requests seen"; fi

note "R10: rbd mirror pool enable with a same-pool clone parent"
ctl=$(rbd mirror pool enable r10c pool 2>&1); crc=$?
mig=$(rbd mirror pool enable r10 pool 2>&1); mrc=$?
echo "  control r10c: rc $crc $ctl"
echo "  migrated r10: rc $mrc $mig"
if [ "$mrc" = 0 ]; then result R10 OK "pool mirroring enabled"
elif [ "$crc" = 0 ]; then result R10 ISSUE "rc $mrc: $(echo "$mig" | tail -1)"
else result R10 INCONCLUSIVE "control failed too"; fi

note "R11: rbd migration prepare of a parent with a clone, after the pool migration"
out=$(rbd migration prepare r11/par r11/par2 2>&1); prc=$?
echo "  rbd migration prepare r11/par r11/par2: rc $prc $(echo "$out" | tail -2 | tr '\n' ' ')"
if [ "$prc" = 0 ]; then
    rbd migration abort r11/par2 >/dev/null 2>&1; echo "  abort: rc $?"
    result R11 OK "prepare succeeded"
else
    result R11 ISSUE "prepare failed: $(echo "$out" | grep -o 'parent is not source image' | head -1)"
fi

note "R12: rbd trash purge --threshold 0 (r12/ti: data in migrated r12d; control r12c/tc: data in r12e)"
rbd trash purge r12 --threshold 0 >/dev/null 2>&1; echo "  purge r12 rc $?"
rbd trash purge r12c --threshold 0 >/dev/null 2>&1; echo "  purge r12c rc $?"
left=$(for p in r12 r12c; do rbd trash ls "$p" --format json | pyj "print(' '.join(x['name'] for x in d))"; done | tr '\n' ' ')
echo "  left in the trash: '$left'"
case "$left" in
*ti*) case "$left" in *tc*) result R12 INCONCLUSIVE "nothing purged" ;;
                          *) result R12 ISSUE "ti (migrated data pool) not purged, control tc purged" ;; esac ;;
*) result R12 OK "both purged" ;;
esac

note "C13: pool snapshots on CephFS pools of file systems made after a migration"
ceph fs new fs13 s13m s13d --force >/dev/null
out=$(ceph osd pool mksnap s13d x 2>&1); src=$?
echo "  osd pool mksnap s13d x (s13d is fs13's data pool): rc $src $out"
[ "$src" = 0 ] && ceph osd pool rmsnap s13d x >/dev/null 2>&1
[ "$src" = 0 ] && result C13-mksnap ISSUE "pool snapshot allowed on an fs pool" \
    || result C13-mksnap OK "refused: $out"
out=$(ceph fs new fs13c h13cm h13c --force 2>&1); crc=$?
echo "  control fs new on h13c (pool snap, not migrated): rc $crc $out"
out=$(ceph fs new fs13b h13m h13d --force 2>&1); hrc=$?
echo "  fs new on h13d (pool snap taken before its migration): rc $hrc $out"
if [ "$hrc" = 0 ] && [ "$crc" != 0 ]; then result C13-has_snaps ISSUE "fs new accepted a pool with pool snaps"
elif [ "$hrc" != 0 ]; then result C13-has_snaps OK "refused: $out"
else result C13-has_snaps INCONCLUSIVE "control was accepted too"; fi
for f in fs13 fs13b fs13c; do ceph fs fail "$f" >/dev/null 2>&1; ceph fs rm "$f" --yes-i-really-mean-it >/dev/null 2>&1; done

note "C14: rados cppool of a pool with selfmanaged snaps"
ctl=$(rados cppool s14c s14copy 2>&1); crc=$?
mig=$(rados cppool s14 s14copy 2>&1); mrc=$?
echo "  control s14c: rc $crc $(echo "$ctl" | grep -m1 -o 'has selfmanaged snaps')"
echo "  migrated s14: rc $mrc $(echo "$mig" | grep -m1 -o 'has selfmanaged snaps')"
if echo "$mig" | grep -q 'has selfmanaged snaps'; then result C14 OK "selfmanaged snaps seen"
elif echo "$ctl" | grep -q 'has selfmanaged snaps'; then result C14 ISSUE "the migrated pool's selfmanaged snaps were not seen"
else result C14 INCONCLUSIVE "control did not warn either"; fi

note "T84269: fs ls, fs status, fs volume info"
ls=$(ceph fs ls 2>&1 | grep 'name: pmv')
echo "  $ls"
case "$ls" in *.migrate-*) result T84269-fs_ls ISSUE "$ls" ;; *cephfs.pmv.data*) result T84269-fs_ls OK "$ls" ;;
              *) result T84269-fs_ls INCONCLUSIVE "$ls" ;; esac
st=$(ceph fs status pmv -f json | pyj "print(' '.join(p['name'] for p in d['pools']))")
case "$st" in *.migrate-*) result T84269-fs_status ISSUE "pools $st" ;; *) result T84269-fs_status OK "pools $st" ;; esac
vi=$(ceph fs volume info pmv 2>&1 | pyj "print(' '.join(p['name'] for p in d['pools']['data']))" 2>&1)
case "$vi" in *.migrate-*) result T84269-volume_info ISSUE "data pools $vi" ;; *) result T84269-volume_info OK "data pools $vi" ;; esac

note "C15: cephfs-data-scan scan_extents naming pmsd (pms failed first)"
ceph fs fail pms >/dev/null
out=$(timeout 300 "$BUILD/bin/cephfs-data-scan" -c "$CONF" scan_extents --filesystem pms pmsd 2>&1); drc=$?
echo "  rc $drc: $(echo "$out" | grep -v '^$' | tail -2 | tr '\n' ' ')"
timeout 300 "$BUILD/bin/cephfs-data-scan" -c "$CONF" cleanup --filesystem pms >/dev/null 2>&1
if echo "$out" | grep -q 'is not the main CephFS data pool'; then result C15 ISSUE "pmsd refused as not the main data pool"
elif [ "$drc" = 0 ]; then result C15 OK "scan_extents ran on pmsd"
else result C15 INCONCLUSIVE "rc $drc"; fi

note "M17: osd pool rename of a stub"
RN_STUB=$(stub_of rn)
out=$(ceph osd pool rename "$RN_STUB" rnx 2>&1); mrc=$?
echo "  osd pool rename $RN_STUB rnx: rc $mrc $out"
[ "$mrc" = 0 ] && result M17 ISSUE "the stub was renamed" || result M17 OK "refused: $out"

note "T84269: fs volume rename / rm"
TIP_ID=$(pid cephfs.pmv.data); STUB_ID=$(pid "$(stub_of cephfs.pmv.data)")
ceph fs fail pmv >/dev/null
ceph fs set pmv refuse_client_session true --yes-i-really-mean-it >/dev/null 2>&1 \
    || ceph fs set pmv refuse_client_session true >/dev/null
out=$(ceph fs volume rename pmv pmv2 --yes-i-really-mean-it 2>&1); echo "  fs volume rename: rc $? $out"
names=$(pools_json | pyj "
print(' '.join('%s:%s:%s' % (x['pool_id'], x['pool_name'], x.get('application_metadata', {}).get('cephfs', {}))
               for x in d if x['pool_id'] in ($TIP_ID, $STUB_ID)))")
echo "  data pool chain (id:name:cephfs app): $names"
# with more than one data pool the volume's pools keep their names, and only
# their application metadata names the new volume: that of the pool that
# holds the data must
case "$names" in
*"$TIP_ID:"*":{'data': 'pmv2'}"*) result T84269-rename OK "$names" ;;
*) result T84269-rename ISSUE "the pool holding the data still names the old volume: $names" ;;
esac
out=$(ceph fs volume rm pmv2 --yes-i-really-mean-it 2>&1); vrc=$?
echo "  fs volume rm pmv2: rc $vrc $out"
left=$(pools_json | pyj "print(len([x for x in d if x['pool_id'] in ($TIP_ID, $STUB_ID)]))")
[ "$vrc" = 0 ] && [ "$left" = 0 ] && result T84269-rm OK "volume and its data pool chain removed" \
    || result T84269-rm ISSUE "rc $vrc, $left pool(s) of the data pool chain left: $out"

note "L: display only"
echo "  osd pool ls detail id for r1p: $(ceph osd pool ls detail -f json | pyj "print([x['pool_id'] for x in d if x['pool_name']=='r1p'][0])"), osd dump id: $(ceph osd dump -f json | pyj "print([x['pool'] for x in d['pools'] if x['pool_name']=='r1p'][0])")"
echo "  rados df lists stubs: $(rados df -f json | pyj "print(any(p['name'].startswith('.migrate-') for p in d['pools']))")"
RU_STUB=$(stub_of ru)
ceph osd pool rm ru ru --yes-i-really-really-mean-it >/dev/null
migrate_wait ru2 >/dev/null
RU2_STUB=$(stub_of ru2)
echo "  ru's stub was $RU_STUB; after deleting ru, ru2's stub is $RU2_STUB"
[ "$RU_STUB" = "$RU2_STUB" ] && result L-reuse INFO "$RU_STUB was reused for an unrelated pool" \
    || result L-reuse INFO "not reused ($RU_STUB, $RU2_STUB)"

note "summary ($(git -C "$SRC" log --oneline -1))"
issues=0
for id in "${ORDER[@]}"; do
    printf '  %-22s %-13s %s\n' "$id" "${RES[$id]}" "${DESC[$id]}"
    [ "${RES[$id]}" = ISSUE ] && issues=$((issues + 1))
done
echo "  $issues ISSUE result(s); logs: $DEST"
