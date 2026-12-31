#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Replay #110 against the actual worker with a virtual clock and no device I/O.
set -euo pipefail
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
src=../../scripts/elden_powerkey_sleep.c
{
cat <<'C'
#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sysexits.h>
#include <sys/types.h>
typedef int io_service_t;
typedef struct { io_service_t svc; uint64_t seq; } PowerSleepTask;
static uint64_t clockMs, readyAt, cancelAt, ackAt, loginAt = 250;
static bool gLoginQuick, owned;
static uint64_t currentSeq = 4, gLastPowerAckAtMs;
static int blanks, lockCalls;
static bool current_display_request(uint64_t gen) { return gen == 1; }
static bool request_display_lock(uint64_t gen, const char *cmd) {
  assert(gen == 1 && !strcmp(cmd, "lock"));
  ++lockCalls;
  return false;
}
static bool display_sleep_now(void) { ++blanks; return true; }
static int ctlCalls, ctlResult, probes;
static uint64_t offConsoleAt = UINT64_MAX;
static bool slowCtl;
static uint64_t now_ms(void) { return clockMs; }
static void usleep(unsigned us) { clockMs += us / 1000; }
static bool is_seq_still_pending(int svc, uint64_t seq) {
  return svc == 1 && seq == currentSeq && clockMs < cancelAt;
}
static bool is_console_at_loginwindow(uid_t *uid) {
  if (uid) *uid = 501;
  return clockMs >= loginAt; // Console UID changes before the handoff.
}
#define kPowerKeyAckPath "mock"
static bool read_shared_file(const char *path, char *buf, size_t size) {
  assert(!strcmp(path, "mock"));
  const char *msg = !owned || clockMs < 60 ? "OFFCONSOLE 40 QUICK" :
                    clockMs >= readyAt ? "OFFCONSOLE 4 QUICK" : "PRELOCK 4 QUICK";
  snprintf(buf, size, "%s\n", msg);
  return true;
}
static void ack_kernel_sleep(uint64_t seq) {
  assert(seq == currentSeq && !ackAt && clockMs < cancelAt);
  ackAt = clockMs;
}
static int spawn_unlock_ctl_in_session(uid_t uid, const char *cmd) {
  assert(uid == 501);
  if (!strcmp(cmd, "verify-offconsole")) {
    ++probes;
    return clockMs >= offConsoleAt ? EXIT_SUCCESS : EX_TEMPFAIL;
  }
  assert(!strcmp(cmd, "lock"));
  if (slowCtl) clockMs += 3000;
  ++ctlCalls;
  return ctlResult;
}
#define key_mode() 1
#define lock_on_sleep_enabled() true
#define is_elden_unlock_authdb_enabled() true
#define cancel_pending_wake_rescue() ((void)0)
#define write_shared_file(...) ((void)0)
#define notify_post(...) ((void)0)
#define notify_cancel_if_latest(...) ((void)0)
#define IOObjectRelease(...) ((void)0)
#define os_log_info(...) ((void)0)
#define quick_wake_window(...) ((void)0)
C
sed -n '
  /^#define kHandoffTimeoutMs/p
  /^#define kDeferWatchdogMs/p
  /^static bool ack_matches(/,/^}/p
  /^static uint64_t gHandoffSeq/,/^static void \*sleep_display_now_legacy(/p
  /^static void \*sleep_display_now_legacy(/,/^}/ { /^static void \*sleep_display_now_legacy(/!p; }
' "$src"
cat <<'C'
static uint64_t replay(uint64_t ready, uint64_t cancel, bool owner, int result) {
  gHandoffSeq = gFallbackSeq = probes = 0;
  readyAt = ready;
  cancelAt = cancel;
  clockMs = ackAt = ctlCalls = 0;
  owned = owner;
  ctlResult = result;
  PowerSleepTask *task = malloc(sizeof(*task));
  *task = (PowerSleepTask){1, 4};
  power_sleep_worker(task);
  assert(!owner || !ctlCalls);
  return ackAt;
}
int main(void) {
  const unsigned delays[] = {150, 4699, 4701, 5001, 6917, 8100};
  for (unsigned i = 0; i < sizeof(delays)/sizeof(*delays); ++i) {
    unsigned t = delays[i];
    uint64_t ack = replay(t, UINT64_MAX, true, EX_TEMPFAIL);
    assert(ack >= t + 20 && ack < t + (t >= kHandoffTimeoutMs ? 70 : 35));
  }
  loginAt = 6300;
  assert(replay(5100, UINT64_MAX, true, EX_TEMPFAIL) >= loginAt + 20);
  assert(!replay(5100, 6000, true, EX_TEMPFAIL)); // cancel while retrying readiness
  loginAt = 250;
  assert(!replay(5100, 4900, true, EX_TEMPFAIL)); // second press
  assert(gHandoffSeq == 4 && clockMs >= 250);
  // A third press sees loginwindow, while the cancelled switch is still pending.
  currentSeq = 5;
  cancelAt = UINT64_MAX;
  PowerSleepTask *next = malloc(sizeof(*next));
  *next = (PowerSleepTask){1, currentSeq};
  power_sleep_worker(next);
  assert(ackAt >= 5120 && !gHandoffSeq && !ctlCalls);
  currentSeq = 4;
  assert(!replay(5100, 5110, true, EX_TEMPFAIL)); // during settle
  assert(!replay(UINT64_MAX, UINT64_MAX, true, EX_TEMPFAIL));
  assert(clockMs >= kDeferWatchdogMs); // no synthetic ACK on timeout
  assert(!replay(UINT64_MAX, UINT64_MAX, false, EX_TEMPFAIL));
  sleep_display_now_legacy((void *)1);
  assert(!blanks && !lockCalls); // no watchdog blank after unresolved ctl
  owned = true;
  readyAt = clockMs + 500;
  sleep_display_now_legacy((void *)1);
  assert(clockMs >= readyAt + 20);
  assert(blanks == 1 && !lockCalls && !gHandoffSeq);
  sleep_display_now_legacy((void *)1);
  assert(blanks == 2 && lockCalls == 1); // independent legacy request
  loginAt = UINT64_MAX; // ctl success alone cannot establish console readiness.
  assert(!replay(UINT64_MAX, UINT64_MAX, false, EXIT_SUCCESS) && ctlCalls == 1);
  loginAt = 250;
  assert(replay(UINT64_MAX, UINT64_MAX, false, EXIT_SUCCESS) && ctlCalls == 1);
  // No EldenStatus. ctl times out at 3 s, then the Aqua session resigns.
  slowCtl = true;
  offConsoleAt = 5600;
  assert(replay(UINT64_MAX, UINT64_MAX, false, EX_TEMPFAIL) >= offConsoleAt);
  assert(ctlCalls == 1 && probes > 0 && !gHandoffSeq);
  offConsoleAt = 11500;
  assert(!replay(UINT64_MAX, UINT64_MAX, false, EX_TEMPFAIL));
  sleep_display_now_legacy((void *)1);
  assert(clockMs >= offConsoleAt && blanks == 3 && !gHandoffSeq && ctlCalls == 1);
  offConsoleAt = 16000;
  assert(!replay(UINT64_MAX, UINT64_MAX, false, EX_TEMPFAIL));
  assert(gHandoffSeq == 4 && ctlCalls == 1);
  currentSeq = 5;
  next = malloc(sizeof(*next));
  *next = (PowerSleepTask){1, currentSeq};
  power_sleep_worker(next);
  assert(ackAt >= offConsoleAt && !gHandoffSeq && ctlCalls == 1);
  puts("PASS: slow OFFCONSOLE, cancellation, missing ACK and late ctl verification");
}
C
} > "$tmp/worker.c"
cc -std=c11 -Wall -Wextra -Werror "$tmp/worker.c" -o "$tmp/worker"
"$tmp/worker"
