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
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sysexits.h>
#include <sys/types.h>
typedef int io_service_t;
typedef struct { io_service_t svc; uint64_t seq; } PowerSleepTask;
static uint64_t clockMs, readyAt, cancelAt, ackAt;
static bool gLoginQuick, owned;
static int ctlCalls, ctlResult;
static uint64_t now_ms(void) { return clockMs; }
static void usleep(unsigned us) { clockMs += us / 1000; }
static bool is_seq_still_pending(int svc, uint64_t seq) {
  return svc == 1 && seq == 4 && clockMs < cancelAt;
}
static bool is_console_at_loginwindow(uid_t *uid) {
  if (uid) *uid = 501;
  return clockMs >= 250; // Console UID changes before the handoff.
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
  assert(seq == 4 && !ackAt && clockMs < cancelAt);
  ackAt = clockMs;
}
static int spawn_unlock_ctl_in_session(uid_t uid, const char *cmd) {
  assert(uid == 501 && !strcmp(cmd, "lock"));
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
sed -n '/^#define kDeferWatchdogMs/p; /^static bool ack_matches(/,/^}/p; /^static void \*power_sleep_worker(/,/^}/p' "$src"
cat <<'C'
static uint64_t replay(uint64_t ready, uint64_t cancel, bool owner, int result) {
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
    assert(ack >= t + 20 && ack < t + 35);
  }
  assert(!replay(5100, 4900, true, EX_TEMPFAIL)); // second press
  assert(!replay(5100, 5110, true, EX_TEMPFAIL)); // during settle
  assert(!replay(UINT64_MAX, UINT64_MAX, true, EX_TEMPFAIL));
  assert(clockMs >= kDeferWatchdogMs); // no synthetic ACK on timeout
  assert(!replay(UINT64_MAX, UINT64_MAX, false, EX_TEMPFAIL));
  assert(replay(UINT64_MAX, UINT64_MAX, false, EXIT_SUCCESS) && ctlCalls == 1);
  puts("PASS: slow OFFCONSOLE, cancellation, missing ACK and ctl fallback");
}
C
} > "$tmp/worker.c"
cc -std=c11 -Wall -Wextra -Werror "$tmp/worker.c" -o "$tmp/worker"
"$tmp/worker"
