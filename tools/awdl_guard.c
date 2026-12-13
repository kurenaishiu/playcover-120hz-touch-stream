#include <errno.h>
#include <net/if.h>
#include <net/route.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t g_running = 1;

static void handle_signal(int sig) {
  (void)sig;
  g_running = 0;
}

static int install_signal_handlers(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = handle_signal;
  sigemptyset(&sa.sa_mask);
  /* Intentionally omit SA_RESTART so select()/read() wake up promptly on signal. */
  sa.sa_flags = 0;

  if (sigaction(SIGINT, &sa, NULL) != 0) {
    return -1;
  }
  if (sigaction(SIGTERM, &sa, NULL) != 0) {
    return -1;
  }
  if (sigaction(SIGHUP, &sa, NULL) != 0) {
    return -1;
  }
  return 0;
}

static int get_if_flags(int ioctl_fd, const char *ifname, short *out_flags) {
  struct ifreq ifr;
  memset(&ifr, 0, sizeof(ifr));
  snprintf(ifr.ifr_name, sizeof(ifr.ifr_name), "%s", ifname);

  if (ioctl(ioctl_fd, SIOCGIFFLAGS, &ifr) != 0) {
    return -1;
  }
  *out_flags = ifr.ifr_flags;
  return 0;
}

static int set_if_up(int ioctl_fd, const char *ifname, int up) {
  struct ifreq ifr;
  memset(&ifr, 0, sizeof(ifr));
  snprintf(ifr.ifr_name, sizeof(ifr.ifr_name), "%s", ifname);

  if (ioctl(ioctl_fd, SIOCGIFFLAGS, &ifr) != 0) {
    return -1;
  }

  short new_flags = up ? (short)(ifr.ifr_flags | IFF_UP) : (short)(ifr.ifr_flags & ~IFF_UP);
  if (new_flags == ifr.ifr_flags) {
    return 0;
  }

  ifr.ifr_flags = new_flags;
  if (ioctl(ioctl_fd, SIOCSIFFLAGS, &ifr) != 0) {
    return -1;
  }
  return 1;
}

static void log_suppressed(unsigned long count, time_t *last_log_time, unsigned long *last_logged_count) {
  if (count == *last_logged_count) {
    return;
  }
  time_t now = time(NULL);
  if (now - *last_log_time >= 1) {
    printf("[awdl_guard] Suppressed awdl0 wake-up #%lu\n", count);
    fflush(stdout);
    *last_log_time = now;
    *last_logged_count = count;
  }
}

int main(int argc, char *argv[]) {
  if (geteuid() != 0) {
    const char *prog = (argc > 0 && argv && argv[0]) ? argv[0] : "awdl_guard";
    fprintf(stderr, "Usage: sudo %s\n", prog);
    return 1;
  }

  if (install_signal_handlers() != 0) {
    perror("sigaction");
    return 1;
  }

  const char *ifname = "awdl0";
  unsigned int awdl_idx = if_nametoindex(ifname);
  if (awdl_idx == 0) {
    fprintf(stderr, "Error: interface %s not found\n", ifname);
    return 1;
  }

  int ioctl_fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (ioctl_fd < 0) {
    perror("socket(AF_INET)");
    return 1;
  }

  int rt_fd = socket(PF_ROUTE, SOCK_RAW, 0);
  if (rt_fd < 0) {
    perror("socket(PF_ROUTE)");
    close(ioctl_fd);
    return 1;
  }

  if (set_if_up(ioctl_fd, ifname, 0) < 0) {
    perror("SIOCSIFFLAGS (down)");
    close(rt_fd);
    close(ioctl_fd);
    return 1;
  }

  printf("[awdl_guard] awdl0 paused (ifindex=%u) for low-jitter Wi-Fi streaming.\n", awdl_idx);
  printf("[awdl_guard] Press Ctrl+C when finished to automatically restore AirDrop / Universal Clipboard.\n");
  fflush(stdout);

  unsigned long suppressed_count = 0;
  unsigned long last_logged_count = 0;
  time_t last_log_time = 0;

  while (g_running) {
    fd_set readfds;
    FD_ZERO(&readfds);
    FD_SET(rt_fd, &readfds);

    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 500000;

    int sel = select(rt_fd + 1, &readfds, NULL, NULL, &tv);
    if (sel < 0) {
      if (errno == EINTR) {
        continue;
      }
      perror("select");
      break;
    }

    if (sel == 0) {
      short flags = 0;
      if (get_if_flags(ioctl_fd, ifname, &flags) == 0 && (flags & IFF_UP)) {
        if (set_if_up(ioctl_fd, ifname, 0) > 0) {
          suppressed_count++;
          log_suppressed(suppressed_count, &last_log_time, &last_logged_count);
        }
      }
      continue;
    }

    if (FD_ISSET(rt_fd, &readfds)) {
      union {
        char raw[4096];
        struct rt_msghdr rtm;
      } msgbuf;

      ssize_t n = read(rt_fd, msgbuf.raw, sizeof(msgbuf.raw));
      if (n < 0) {
        if (errno == EINTR) {
          continue;
        }
        perror("read(PF_ROUTE)");
        break;
      }

      size_t offset = 0;
      while (offset + sizeof(struct rt_msghdr) <= (size_t)n) {
        struct rt_msghdr rtm_hdr;
        memcpy(&rtm_hdr, msgbuf.raw + offset, sizeof(rtm_hdr));

        if (rtm_hdr.rtm_msglen < sizeof(struct rt_msghdr) ||
            offset + rtm_hdr.rtm_msglen > (size_t)n) {
          break;
        }

        if (rtm_hdr.rtm_version == RTM_VERSION &&
            rtm_hdr.rtm_type == RTM_IFINFO &&
            rtm_hdr.rtm_msglen >= sizeof(struct if_msghdr)) {
          struct if_msghdr ifm;
          memcpy(&ifm, msgbuf.raw + offset, sizeof(ifm));
          if (ifm.ifm_index == awdl_idx && (ifm.ifm_flags & IFF_UP)) {
            int res = set_if_up(ioctl_fd, ifname, 0);
            if (res > 0) {
              suppressed_count++;
              log_suppressed(suppressed_count, &last_log_time, &last_logged_count);
            }
          }
        }

        offset += rtm_hdr.rtm_msglen;
      }
    }
  }

  printf("\n[awdl_guard] Restoring awdl0...\n");
  if (set_if_up(ioctl_fd, ifname, 1) < 0) {
    perror("SIOCSIFFLAGS (restore)");
    close(rt_fd);
    close(ioctl_fd);
    return 1;
  }

  printf("[awdl_guard] awdl0 restored (AirDrop / Universal Clipboard active). Total interceptions: %lu\n",
         suppressed_count);
  fflush(stdout);

  close(rt_fd);
  close(ioctl_fd);
  return 0;
}
