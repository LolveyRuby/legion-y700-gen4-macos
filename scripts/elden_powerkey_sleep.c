// SPDX-License-Identifier: BSD-2-Clause-Patent
// Event-driven power-key lock-then-sleep bridge for Lenovo Y700 Gen 4 (TB322FC / elden).
//
// Two paths supported cleanly via Sm8750Policy IOService interest notifications (<1 ms wakeup, 0% idle CPU):
//   1. sm8750-sleep=1 (active s2idle state=3 baseline):
//      - Registers machdep.sm8750_policy_sleep_defer = 10000 ms (cleared to 0 on exit) so Sm8750Policy
//        defers kIOPMSleepNow on short power-key presses while the screen is awake (with a bounded kernel
//        watchdog fallback so the power key can never stop working if userspace hangs).
//      - When sm8750-policy-power-sleep-seq increments:
//          * If EldenUnlock AuthDB is OFF:
//            immediately acks machdep.sm8750_policy_sleep_ack = seq (<2 ms, zero extra latency).
//          * On a locked console, reuse the last confirmed quick-wake preference.
//          * Otherwise (desktop UID >= 500 + AuthDB ON):
//            writes seq to /Users/Shared/elden-powerkey-req and posts "org.elden.powerkey.prelock" so
//            EldenStatus raises its curtain and writes "PRELOCK <seq>" after submitting the
//            switch. The bridge starts its fallback after 300 ms without an owner.
//            Waits specifically for EldenStatus's "OFFCONSOLE <seq>" (written inside
//            NSWorkspace.sessionDidResignActiveNotification at the exact millisecond FUSServer
//            sessionWentOffConsole completes AFTER EldenUnlockPlugin UI SHOWN — NOT the premature
//            SCDynamicStoreCopyConsoleUser flip!), aborting and posting "org.elden.powerkey.cancel"
//            immediately if the user double-presses the power button (pending != seq).
//            After OFFCONSOLE (+20 ms settle and optional display-only grace), writes machdep.sm8750_policy_sleep_ack = seq
//            so Sm8750Policy invokes the exact kernel kIOPMSleepNow -> s2idle state=3 deep sleep path.
//   2. sm8750-sleep=0 (legacy display-sleep fallback):
//      - Watches sm8750-policy-display-sleep-seq and runs optional lock + pmset displaysleepnow.
//   3. System-level native screen-lock wake rescue (independent of EldenStatus.app):
//      - Watches IOPMrootDomain (kIOMessageSystemHasPoweredOn) and NativeGopDisplay/IODisplayWrangler
//        (kIOMessageDeviceHasPoweredOn). After a 1.5 s debounced grace window (giving EldenStatus first
//        turn), if the console is still on a desktop UID >= 500 with EldenUnlock AuthDB enabled, invokes
//        `elden-unlock-ctl rescue-native-lock` inside the Aqua session, which switches to UID 0 ONLY when
//        CGSSessionScreenIsLocked == true and CGDisplayIsAsleep == false (never during sleep fade).

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <os/log.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sysexits.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// Slow login sessions can take >7 s (#110). Older kernels clamp this to 6000.
// This is a failure bound, not a delay on the normal OFFCONSOLE path.
#define kHandoffTimeoutMs      4700
#define kDeferWatchdogMs       10000
#define kUnlockSockPath        "/var/run/org.elden.unlock.sock"
#define kLockOnSleepFlagPath   "/Users/Shared/elden-lock-on-sleep"
#define kPowerKeyReqPath       "/Users/Shared/elden-powerkey-req"
#define kPowerKeyAckPath       "/Users/Shared/elden-powerkey-ack"
#define kNotifyPrelock         "org.elden.powerkey.prelock"
#define kNotifyCancel          "org.elden.powerkey.cancel"

typedef struct {
  io_service_t svc;
  io_object_t interest;
  io_service_t displaySvc;
  io_object_t displayInterest;
  io_connect_t rootPowerPort;
  io_object_t rootPowerNotifier;
  IONotificationPortRef rootPowerNotifyPort;
  IONotificationPortRef notifyPort;
  uint64_t lastDisplaySeq;
  bool haveDisplaySeq;
  uint64_t lastPowerSeq;
  bool havePowerSeq;
  uint64_t lastPendingSeq;
} BridgeState;

static volatile sig_atomic_t gStopping = 0;
static volatile uint64_t gLatestPowerSeq = 0;
static volatile uint64_t gWakeRescueGen = 0;
static volatile uint64_t gLastPowerAckAtMs = 0;
// A new desktop prelock publishes the preference for subsequent presses at loginwindow.
static bool gLoginQuick = false;
static CFRunLoopRef gMainRunLoop = NULL;

static uint64_t now_ms(void) {
  struct timespec ts = {0, 0};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static bool write_sysctl_int(const char *name, int val) {
  return sysctlbyname(name, NULL, NULL, &val, sizeof(val)) == 0;
}

static void set_kernel_defer_ms(int ms) {
  (void)write_sysctl_int("machdep.sm8750_policy_sleep_defer", ms);
}

static bool is_console_at_loginwindow(uid_t *outDesktopUid);

static int key_mode(void) {
  int mode = 0;
  size_t size = sizeof(mode);
  if (sysctlbyname("machdep.sm8750_policy_key_mode", &mode, &size, NULL, 0) != 0) return 0;
  return mode;
}

static void ack_kernel_sleep(uint64_t seq) {
  if (seq == 0) return;
  // Lock-only still requires a login window after the verified handoff.
  if (key_mode() == 2 && !is_console_at_loginwindow(NULL)) return;
  int v = (int)(seq & 0x7fffffffULL);
  __atomic_store_n(&gLastPowerAckAtMs, now_ms(), __ATOMIC_RELEASE);
  (void)write_sysctl_int("machdep.sm8750_policy_sleep_ack", v);
}

static void on_exit_signal(int sig) {
  (void)sig;
  gStopping = 1;
  int zero = 0;
  (void)sysctlbyname("machdep.sm8750_policy_sleep_defer", NULL, NULL, &zero, sizeof(zero));
  if (gMainRunLoop) CFRunLoopStop(gMainRunLoop);
}

static void write_shared_file(const char *path, const char *text) {
  // Non-atomic O_TRUNC write avoids sticky /Users/Shared rename EPERM (Pitfall #29).
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0666);
  if (fd >= 0) {
    size_t len = strlen(text);
    if (len > 0) (void)write(fd, text, len);
    close(fd);
    chmod(path, 0666);
  }
}

static bool read_shared_file(const char *path, char *buf, size_t cap) {
  if (!buf || cap == 0) return false;
  buf[0] = '\0';
  int fd = open(path, O_RDONLY);
  if (fd < 0) return false;
  ssize_t n = read(fd, buf, cap - 1);
  close(fd);
  if (n < 0) return false;
  buf[n] = '\0';
  return true;
}

static bool read_u64_prop(io_service_t svc, CFStringRef key, uint64_t *out) {
  if (svc == IO_OBJECT_NULL) return false;
  CFTypeRef ref = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
  if (!ref) return false;
  bool ok = false;
  if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
    int64_t val = 0;
    if (CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &val) && val >= 0) {
      *out = (uint64_t)val;
      ok = true;
    }
  }
  CFRelease(ref);
  return ok;
}

static bool lock_on_sleep_enabled(void) {
  char buf[16];
  // Default enabled when EldenUnlock AuthDB is active; explicit '0' still opts out.
  if (!read_shared_file(kLockOnSleepFlagPath, buf, sizeof(buf))) return true;
  return buf[0] != '0';
}

static bool is_console_at_loginwindow(uid_t *outDesktopUid) {
  uid_t uid = 0;
  gid_t gid = 0;
  CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, &uid, &gid);
  if (!user) {
    if (outDesktopUid) *outDesktopUid = 0;
    return true;
  }
  bool atLogin = (uid == 0 || CFEqual(user, CFSTR("loginwindow")) || CFStringGetLength(user) == 0);
  CFRelease(user);
  if (outDesktopUid) *outDesktopUid = atLogin ? 0 : uid;
  return atLogin;
}

static bool is_elden_unlock_authdb_enabled(void) {
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return false;
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  struct timeval tv = {0, 180000};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  strlcpy(addr.sun_path, kUnlockSockPath, sizeof(addr.sun_path));
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    return false;
  }
  static const char req[] = "{\"cmd\":\"status\"}\n";
  if (write(fd, req, sizeof(req) - 1) != (ssize_t)(sizeof(req) - 1)) {
    close(fd);
    return false;
  }
  char buf[2048];
  size_t total = 0;
  while (total + 1 < sizeof(buf)) {
    ssize_t n = read(fd, buf + total, sizeof(buf) - 1 - total);
    if (n <= 0) break;
    total += (size_t)n;
    if (memchr(buf, '\n', total) != NULL) break;
  }
  close(fd);
  buf[total] = '\0';
  return strstr(buf, "\"authdbEnabled\":true") != NULL;
}

static int spawn_unlock_ctl_in_session(uid_t desktopUid, const char *subcmd) {
  if (desktopUid < 500 || !subcmd) return EXIT_FAILURE;
  if (access("/usr/local/bin/elden-unlock-ctl", X_OK) != 0) return EXIT_FAILURE;
  char uidBuf[32];
  char userSpec[32];
  snprintf(uidBuf, sizeof(uidBuf), "%u", (unsigned)desktopUid);
  snprintf(userSpec, sizeof(userSpec), "#%u", (unsigned)desktopUid);
  char *const argv[] = {"/bin/launchctl", "asuser", uidBuf, "/usr/bin/sudo", "-u", userSpec,
                        "/usr/local/bin/elden-unlock-ctl", (char *)subcmd, NULL};
  pid_t pid = 0;
  if (posix_spawn(&pid, "/bin/launchctl", NULL, NULL, argv, environ) != 0 || pid <= 0) return EXIT_FAILURE;
  int status = 0;
  pid_t done;
  do { done = waitpid(pid, &status, 0); } while (done < 0 && errno == EINTR);
  return done == pid && WIFEXITED(status) ? WEXITSTATUS(status) : EXIT_FAILURE;
}

static void cancel_pending_wake_rescue(void) {
  __atomic_add_fetch(&gWakeRescueGen, 1ULL, __ATOMIC_ACQ_REL);
}

static bool current_display_request(uint64_t gen) {
  return !gStopping && __atomic_load_n(&gWakeRescueGen, __ATOMIC_ACQUIRE) == gen;
}

// A busy descriptor alone does not imply that its owner submitted a switch.
// Cover one ctl verification window without following the user into another session.
static bool request_display_lock(uint64_t gen, const char *command) {
  const uint64_t start = now_ms();
  uid_t uid = 0;
  if (is_console_at_loginwindow(&uid) || !is_elden_unlock_authdb_enabled()) return false;
  while (current_display_request(gen) && now_ms() - start < 4000ULL) {
    uid_t current = 0;
    if (is_console_at_loginwindow(&current) || current != uid) return false;
    if (spawn_unlock_ctl_in_session(uid, command) != EX_TEMPFAIL) return true;
    usleep(200000);
  }
  return false;
}

static void *wake_rescue_worker(void *arg) {
  const uint64_t myGen = (uint64_t)(uintptr_t)arg;
  // Give EldenStatus first turn (150 ms + 850 ms) and let WindowServer settle after wake.
  const uint64_t t0 = now_ms();
  while (now_ms() - t0 < 1500ULL) {
    if (!current_display_request(myGen)) return NULL;
    usleep(100000);
  }
  (void)request_display_lock(myGen, "rescue-native-lock");
  return NULL;
}

static void schedule_display_worker(void *(*worker)(void *)) {
  if (gStopping) return;
  const uint64_t myGen = __atomic_add_fetch(&gWakeRescueGen, 1ULL, __ATOMIC_ACQ_REL);
  pthread_t th;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  (void)pthread_create(&th, &attr, worker, (void *)(uintptr_t)myGen);
  pthread_attr_destroy(&attr);
}

typedef struct {
  io_service_t svc;
  uint64_t seq;
} PowerSleepTask;

static bool is_seq_still_pending(io_service_t svc, uint64_t mySeq) {
  if (gStopping) return false;
  if (__atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) != mySeq) return false;
  uint64_t pending = 0;
  if (!read_u64_prop(svc, CFSTR("sm8750-policy-power-sleep-pending"), &pending)) return false;
  return pending == mySeq;
}

static bool ack_matches(const char *prefix, uint64_t seq, bool *quick) {
  char want[64];
  snprintf(want, sizeof(want), "%s %llu", prefix, (unsigned long long)seq);
  char got[64];
  if (!read_shared_file(kPowerKeyAckPath, got, sizeof(got))) return false;
  if (strncmp(got, want, strlen(want)) != 0) return false;
  const char *tail = got + strlen(want);
  bool requested = strcmp(tail, " QUICK\n") == 0;
  if (quick) *quick = requested;
  return requested || strcmp(tail, "\n") == 0 || *tail == 0;
}

static bool display_sleep_now(void) {
  char *const argv[] = {"/usr/bin/pmset", "displaysleepnow", NULL};
  pid_t pid = 0;
  if (posix_spawn(&pid, argv[0], NULL, NULL, argv, environ) != 0 || pid <= 0) return false;
  int status = 0;
  pid_t done;
  do { done = waitpid(pid, &status, 0); } while (done < 0 && errno == EINTR);
  return done == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// Preserve the kernel's cancellable pending sequence while the panel is off.
// A second press clears that sequence and wakes the display. A stale worker
// must never put a later session to sleep. The kernel watchdog stays armed.
static void quick_wake_window(io_service_t svc, uint64_t seq, uint64_t start) {
  if (key_mode() != 0) return;
  if (now_ms() - start >= 3900 || !is_seq_still_pending(svc, seq)) return;
  struct stat console;
  if (stat("/dev/console", &console) != 0 || console.st_uid != 0 ||
      !is_console_at_loginwindow(NULL) || !is_seq_still_pending(svc, seq)) return;
  if (!display_sleep_now()) return;
  while (now_ms() - start < 4450 && is_seq_still_pending(svc, seq)) usleep(50000);
}

static void notify_cancel_if_latest(uint64_t seq) {
  if (__atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) == seq) (void)notify_post(kNotifyCancel);
}

// Cancellation retires the sleep request, but cannot retract an Aqua switch.
// Only the matching completion may retire a submission across worker generations.
static uint64_t gHandoffSeq = 0;

// Only ctl-owned attempts may use a later session probe. Keep the original
// Aqua uid paired with its sequence even when a press cancels the sleep.
static pthread_mutex_t gFallbackLock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t gFallbackSeq;
static uid_t gFallbackUid;

static void remember_fallback(uint64_t seq, uid_t uid) {
  pthread_mutex_lock(&gFallbackLock);
  if (__atomic_load_n(&gHandoffSeq, __ATOMIC_ACQUIRE) == seq) {
    gFallbackSeq = seq;
    gFallbackUid = uid;
  }
  pthread_mutex_unlock(&gFallbackLock);
}

static bool verified_fallback(uint64_t seq, uint64_t *nextProbe) {
  if (now_ms() < *nextProbe) return false;
  pthread_mutex_lock(&gFallbackLock);
  const uid_t uid = gFallbackSeq == seq ? gFallbackUid : 0;
  pthread_mutex_unlock(&gFallbackLock);
  if (uid < 500 || !is_console_at_loginwindow(NULL) || ack_matches("PRELOCK", seq, NULL)) return false;
  const int result = spawn_unlock_ctl_in_session(uid, "verify-offconsole");
  *nextProbe = now_ms() + 500;
  return result == EXIT_SUCCESS && __atomic_load_n(&gHandoffSeq, __ATOMIC_ACQUIRE) == seq &&
         !ack_matches("PRELOCK", seq, NULL) && is_console_at_loginwindow(NULL);
}

static void finish_handoff(uint64_t seq) {
  (void)__atomic_compare_exchange_n(&gHandoffSeq, &seq, 0, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

static void *power_sleep_worker(void *arg) {
  PowerSleepTask *task = (PowerSleepTask *)arg;
  const uint64_t mySeq = task->seq;
  io_service_t svc = task->svc;
  free(task);

  const uint64_t t0 = now_ms();
  cancel_pending_wake_rescue();
  if (!is_seq_still_pending(svc, mySeq)) {
    IOObjectRelease(svc);
    return NULL;
  }
  uid_t desktopUid = 0;
  const bool alreadyLocked = is_console_at_loginwindow(&desktopUid);
  const bool wantLock = !alreadyLocked && (key_mode() != 0 ||
                        (lock_on_sleep_enabled() && is_elden_unlock_authdb_enabled()));

  const uint64_t prior = __atomic_load_n(&gHandoffSeq, __ATOMIC_ACQUIRE);
  if (!wantLock && !prior) {
    if (alreadyLocked && __atomic_load_n(&gLoginQuick, __ATOMIC_ACQUIRE)) {
      quick_wake_window(svc, mySeq, t0);
    }
    if (is_seq_still_pending(svc, mySeq)) {
      ack_kernel_sleep(mySeq);
    }
    IOObjectRelease(svc);
    return NULL;
  }

  if (!is_seq_still_pending(svc, mySeq)) {
    IOObjectRelease(svc);
    return NULL;
  }
  const uint64_t handoff = wantLock ? mySeq : prior;
  if (wantLock) {
    uint64_t expected = prior;
    if (!__atomic_compare_exchange_n(&gHandoffSeq, &expected, mySeq, false,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
      IOObjectRelease(svc);
      return NULL;
    }
    char reqBuf[32];
    snprintf(reqBuf, sizeof(reqBuf), "%llu\n", (unsigned long long)mySeq);
    write_shared_file(kPowerKeyReqPath, reqBuf);
    write_shared_file(kPowerKeyAckPath, "");
    (void)notify_post(kNotifyPrelock);
  }

  // PRELOCK only transfers ownership. The console UID can flip before
  // WindowServer finishes switching, so neither UID nor elapsed time is an
  // OFFCONSOLE substitute. The kernel owns the sole fail-safe deadline.
  bool owned = !wantLock;  // Never resubmit from loginwindow.
  bool deferred = false;
  uint64_t nextFallback = 300, nextProbe = 0;
  while (now_ms() - t0 < kDeferWatchdogMs) {
    if (!is_seq_still_pending(svc, mySeq)) {
      notify_cancel_if_latest(mySeq);
      break;
    }
    // At the normal handoff timeout keep the original kernel defer armed.
    // Retry verification only, never the switch. Require a stable login
    // console as well as OFFCONSOLE before releasing a delayed request.
    if (!deferred && now_ms() - t0 >= kHandoffTimeoutMs) {
      deferred = true;
      os_log_info(OS_LOG_DEFAULT, "power-key seq=%llu deferred pending stable handoff", mySeq);
    }
    bool quick = false;
    if (ack_matches("OFFCONSOLE", handoff, &quick) &&
        (!deferred || is_console_at_loginwindow(NULL))) {
      usleep(20000);  // Let the session transition settle, then recheck cancellation.
      if (!is_seq_still_pending(svc, mySeq)) {
        notify_cancel_if_latest(mySeq);
        break;
      }
      if (now_ms() - t0 >= kDeferWatchdogMs) break;
      if (deferred && !is_console_at_loginwindow(NULL)) continue;
      finish_handoff(handoff);
      __atomic_store_n(&gLoginQuick, quick, __ATOMIC_RELEASE);
      if (quick) quick_wake_window(svc, mySeq, t0);
      if (is_seq_still_pending(svc, mySeq)) {
        os_log_info(OS_LOG_DEFAULT, "power-key seq=%llu OFFCONSOLE after %llu ms", mySeq, now_ms() - t0);
        ack_kernel_sleep(mySeq);
      } else {
        notify_cancel_if_latest(mySeq);
      }
      break;
    }
    if ((!wantLock || (!owned && now_ms() - t0 >= 1500)) && verified_fallback(handoff, &nextProbe)) {
      finish_handoff(handoff);
      if (now_ms() - t0 < kDeferWatchdogMs && is_seq_still_pending(svc, mySeq) &&
          is_console_at_loginwindow(NULL)) ack_kernel_sleep(mySeq);
      break;
    }
    if (deferred) {
      usleep(50000);
      continue;
    }
    if (!owned && ack_matches("PRELOCK", mySeq, NULL)) {
      owned = true;
      os_log_info(OS_LOG_DEFAULT, "power-key seq=%llu PRELOCK after %llu ms", mySeq, now_ms() - t0);
    }
    // ctl checks kCGSessionOnConsoleKey in the original Aqua session.
    // EX_TEMPFAIL can mean an unresolved submission, not just gate contention.
    const uint64_t elapsed = now_ms() - t0;
    if (!owned && elapsed >= nextFallback && elapsed < 1500 && is_seq_still_pending(svc, mySeq)) {
      remember_fallback(mySeq, desktopUid);
      const int result = spawn_unlock_ctl_in_session(desktopUid, "lock");
      if (result == EXIT_SUCCESS && is_console_at_loginwindow(NULL) &&
          !ack_matches("PRELOCK", mySeq, NULL)) {
        finish_handoff(mySeq);
        if (is_seq_still_pending(svc, mySeq)) ack_kernel_sleep(mySeq);
        break;
      }
      nextFallback = result == EX_TEMPFAIL ? now_ms() - t0 + 200 : UINT64_MAX;
    }
    usleep(15000);
  }
  IOObjectRelease(svc);
  return NULL;
}

static void *sleep_display_now_legacy(void *arg) {
  const uint64_t gen = (uint64_t)(uintptr_t)arg;
  // The watchdog can emit a display request without a kernel ACK. A busy
  // ctl or an early UID change must never turn that into an unconditional blank.
  const uint64_t pending = __atomic_load_n(&gHandoffSeq, __ATOMIC_ACQUIRE);
  if (pending) {
    // Give a late completion one ctl verification window. A new press or
    // wake invalidates this generation. Never synthesize an ACK on timeout.
    const uint64_t start = now_ms();
    uint64_t nextProbe = 0;
    while (!ack_matches("OFFCONSOLE", pending, NULL)) {
      if (!current_display_request(gen) || now_ms() - start >= 4000ULL ||
          __atomic_load_n(&gHandoffSeq, __ATOMIC_ACQUIRE) != pending) return NULL;
      if (verified_fallback(pending, &nextProbe)) break;
      usleep(50000);
    }
    usleep(20000);
    if (!current_display_request(gen) || !is_console_at_loginwindow(NULL)) return NULL;
    finish_handoff(pending);
  }
  const uint64_t lastAck = __atomic_load_n(&gLastPowerAckAtMs, __ATOMIC_ACQUIRE);
  const bool fromPowerAck = (lastAck != 0) && (now_ms() - lastAck < 2500ULL);
  // A completed power-key handoff (including a USB/DP downgrade) already
  // coordinated the lock. Only independent legacy requests need to start one.
  if (!pending && !fromPowerAck && request_display_lock(gen, "lock")) usleep(120000);
  if (current_display_request(gen) && !__atomic_load_n(&gHandoffSeq, __ATOMIC_ACQUIRE))
    (void)display_sleep_now();
  return NULL;
}

static void check_and_fire(BridgeState *st) {
  if (st->svc == IO_OBJECT_NULL) return;

  // 1. Deferred power-key sleep sequence (sm8750-sleep=1 Plan A path)
  uint64_t pseq = 0;
  if (read_u64_prop(st->svc, CFSTR("sm8750-policy-power-sleep-seq"), &pseq)) {
    if (!st->havePowerSeq) {
      st->lastPowerSeq = pseq;
      st->havePowerSeq = true;
    } else if (pseq > st->lastPowerSeq) {
      st->lastPowerSeq = pseq;
      __atomic_store_n(&gLatestPowerSeq, pseq, __ATOMIC_RELEASE);
      PowerSleepTask *task = (PowerSleepTask *)malloc(sizeof(PowerSleepTask));
      if (task) {
        IOObjectRetain(st->svc);
        task->svc = st->svc;
        task->seq = pseq;
        pthread_t th;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&th, &attr, power_sleep_worker, task) != 0) {
          IOObjectRelease(st->svc);
          free(task);
          // No worker: leave the kernel watchdog armed, never fake a handoff.
        }
        pthread_attr_destroy(&attr);
      }
    }
  }

  // If kernel cancelled a pending deferred sleep (double-press), immediately notify EldenStatus to drop curtain.
  uint64_t pending = 0;
  if (read_u64_prop(st->svc, CFSTR("sm8750-policy-power-sleep-pending"), &pending)) {
    if (st->lastPendingSeq != 0 && pending == 0) {
      (void)notify_post(kNotifyCancel);
    }
    st->lastPendingSeq = pending;
  }

  // 2. Legacy display-sleep sequence (sm8750-sleep=0)
  uint64_t dseq = 0;
  if (read_u64_prop(st->svc, CFSTR("sm8750-policy-display-sleep-seq"), &dseq)) {
    if (!st->haveDisplaySeq) {
      st->lastDisplaySeq = dseq;
      st->haveDisplaySeq = true;
    } else if (dseq > st->lastDisplaySeq) {
      st->lastDisplaySeq = dseq;
      // The event loop must remain available to invalidate a slow ctl on wake.
      schedule_display_worker(sleep_display_now_legacy);
    }
  }
}

static void on_service_interest(void *refcon, io_service_t service, uint32_t messageType,
                                void *messageArgument) {
  (void)service;
  (void)messageArgument;
  BridgeState *st = (BridgeState *)refcon;
  if (!st) return;
  if (messageType == kIOMessageServicePropertyChange) {
    check_and_fire(st);
  } else if (messageType == kIOMessageServiceIsTerminated) {
    if (st->interest != IO_OBJECT_NULL) {
      IOObjectRelease(st->interest);
      st->interest = IO_OBJECT_NULL;
    }
    if (st->svc != IO_OBJECT_NULL) {
      IOObjectRelease(st->svc);
      st->svc = IO_OBJECT_NULL;
    }
    st->haveDisplaySeq = false;
    st->havePowerSeq = false;
    st->lastPendingSeq = 0;
  }
}

static void on_display_interest(void *refcon, io_service_t service, uint32_t messageType,
                                void *messageArgument) {
  (void)service;
  (void)messageArgument;
  BridgeState *st = (BridgeState *)refcon;
  if (!st) return;
  if (messageType == kIOMessageDeviceWillPowerOff) {
    cancel_pending_wake_rescue();
  } else if (messageType == kIOMessageDeviceHasPoweredOn) {
    schedule_display_worker(wake_rescue_worker);
  } else if (messageType == kIOMessageServiceIsTerminated) {
    if (st->displayInterest != IO_OBJECT_NULL) {
      IOObjectRelease(st->displayInterest);
      st->displayInterest = IO_OBJECT_NULL;
    }
    if (st->displaySvc != IO_OBJECT_NULL) {
      IOObjectRelease(st->displaySvc);
      st->displaySvc = IO_OBJECT_NULL;
    }
  }
}

static void on_root_power_callback(void *refcon, io_service_t service, natural_t messageType,
                                   void *messageArgument) {
  (void)service;
  BridgeState *st = (BridgeState *)refcon;
  if (!st) return;
  switch (messageType) {
    case kIOMessageCanSystemSleep:
      if (st->rootPowerPort != IO_OBJECT_NULL) {
        (void)IOAllowPowerChange(st->rootPowerPort, (intptr_t)messageArgument);
      }
      break;
    case kIOMessageSystemWillSleep:
      cancel_pending_wake_rescue();
      if (st->rootPowerPort != IO_OBJECT_NULL) {
        (void)IOAllowPowerChange(st->rootPowerPort, (intptr_t)messageArgument);
      }
      break;
    case kIOMessageSystemHasPoweredOn:
      schedule_display_worker(wake_rescue_worker);
      break;
    default:
      break;
  }
}

static void attach_if_needed(BridgeState *st) {
  if (st->displaySvc == IO_OBJECT_NULL) {
    io_service_t dsvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NativeGopDisplay"));
    if (dsvc == IO_OBJECT_NULL) {
      dsvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayWrangler"));
    }
    if (dsvc != IO_OBJECT_NULL) {
      st->displaySvc = dsvc;
      (void)IOServiceAddInterestNotification(st->notifyPort, dsvc, kIOGeneralInterest,
                                             on_display_interest, st, &st->displayInterest);
    }
  }
  if (st->svc != IO_OBJECT_NULL) return;
  io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Policy"));
  if (svc == IO_OBJECT_NULL) return;
  st->svc = svc;
  uint64_t initial = 0;
  st->lastDisplaySeq = read_u64_prop(svc, CFSTR("sm8750-policy-display-sleep-seq"), &initial) ? initial : 0;
  st->haveDisplaySeq = true;
  uint64_t pinit = 0;
  st->lastPowerSeq = read_u64_prop(svc, CFSTR("sm8750-policy-power-sleep-seq"), &pinit) ? pinit : 0;
  st->havePowerSeq = true;
  __atomic_store_n(&gLatestPowerSeq, st->lastPowerSeq, __ATOMIC_RELEASE);
  (void)IOServiceAddInterestNotification(st->notifyPort, svc, kIOGeneralInterest,
                                         on_service_interest, st, &st->interest);
  // Arm kernel pre-lock defer watchdog once attached to Sm8750Policy.
  set_kernel_defer_ms(kDeferWatchdogMs);
}

static void on_fallback_timer(CFRunLoopTimerRef timer, void *info) {
  (void)timer;
  BridgeState *st = (BridgeState *)info;
  if (!st) return;
  attach_if_needed(st);
  check_and_fire(st);
}

int main(void) {
  signal(SIGPIPE, SIG_IGN);
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = on_exit_signal;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);

  BridgeState st;
  memset(&st, 0, sizeof(st));
  st.notifyPort = IONotificationPortCreate(kIOMainPortDefault);
  if (!st.notifyPort) return 1;

  gMainRunLoop = CFRunLoopGetCurrent();
  CFRunLoopSourceRef src = IONotificationPortGetRunLoopSource(st.notifyPort);
  CFRunLoopAddSource(gMainRunLoop, src, kCFRunLoopDefaultMode);

  st.rootPowerPort = IORegisterForSystemPower(&st, &st.rootPowerNotifyPort,
                                              on_root_power_callback, &st.rootPowerNotifier);
  if (st.rootPowerPort != IO_OBJECT_NULL && st.rootPowerNotifyPort != NULL) {
    CFRunLoopAddSource(gMainRunLoop, IONotificationPortGetRunLoopSource(st.rootPowerNotifyPort),
                       kCFRunLoopDefaultMode);
  }

  attach_if_needed(&st);

  // Low-frequency fallback timer (500 ms) handles early boot attach & older kernels.
  CFRunLoopTimerContext tctx = {0, &st, NULL, NULL, NULL};
  CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
      kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0, on_fallback_timer, &tctx);
  if (timer) {
    CFRunLoopAddTimer(gMainRunLoop, timer, kCFRunLoopDefaultMode);
    CFRelease(timer);
  }

  CFRunLoopRun();

  cancel_pending_wake_rescue();
  set_kernel_defer_ms(0);
  if (st.rootPowerNotifier != IO_OBJECT_NULL) {
    (void)IODeregisterForSystemPower(&st.rootPowerNotifier);
  }
  if (st.rootPowerPort != IO_OBJECT_NULL) {
    (void)IOServiceClose(st.rootPowerPort);
  }
  if (st.rootPowerNotifyPort != NULL) {
    IONotificationPortDestroy(st.rootPowerNotifyPort);
  }
  if (st.displayInterest != IO_OBJECT_NULL) IOObjectRelease(st.displayInterest);
  if (st.displaySvc != IO_OBJECT_NULL) IOObjectRelease(st.displaySvc);
  if (st.interest != IO_OBJECT_NULL) IOObjectRelease(st.interest);
  if (st.svc != IO_OBJECT_NULL) IOObjectRelease(st.svc);
  IONotificationPortDestroy(st.notifyPort);
  return 0;
}
