/* SPDX-License-Identifier: Apache-2.0  (see helper/LICENSE-APACHE-2.0)
 *
 * dfu-helper — reboot a USB-C-connected Apple Silicon Mac into DFU mode by
 * sending Apple's vendor-defined USB-PD message through the host's port
 * controller (Apple "ACE" HPM chip).
 *
 * Port of the DFU path of macvdmtool:
 *   Copyright (C) 2021 The Asahi Linux Contributors
 *   https://github.com/AsahiLinux/macvdmtool
 * which is based on ThunderboltPatcher, Copyright (c) 2019 osy86.
 * Licensed under the Apache License, Version 2.0.
 *
 * Modifications from the original (Apache-2.0 §4(b)): rewritten from C++ to
 * C; reduced to the DFU / reboot paths; added a read-only port listing and
 * automatic selection of the USB-C port an Apple device is attached to;
 * bounded VDM-reply polling; always leaves controller debug mode on exit;
 * output routed through a sink so the code can also be linked into dfu-daemon.
 *
 * Usage:
 *   dfu-helper detect        print "<port>|<product>" for the Apple device in use (no root)
 *   dfu-helper status        list USB-C ports and what is connected (read-only)
 *   dfu-helper dfu           reboot the connected Mac into DFU  (needs root)
 *   dfu-helper reboot        reboot the connected Mac normally  (needs root)
 *
 * Output lines are prefixed for the GUI:  "OK: ...", "ERR: ...", "INFO: ...".
 *
 * Built with -DDFU_HELPER_NO_MAIN, this file is linked into dfu-daemon, which
 * calls dfu_helper_run() and collects the output through a sink callback.
 */

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "dfu-helper.h"

/* ---- output -------------------------------------------------------------- */

static dfu_sink_fn g_sink = NULL;
static void *g_sink_ctx = NULL;

/* All user-facing output goes through here: stdout for the CLI, the sink for the daemon. */
static void out(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void out(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    if (g_sink) {
        char line[512];
        vsnprintf(line, sizeof line, fmt, ap);
        g_sink(line, g_sink_ctx);
    } else {
        vprintf(fmt, ap);
    }
    va_end(ap);
}

/* ---- AppleHPMLib plug-in interface (from AppleHPMLib.h, osy86) ---------- */

#define kAppleHPMLibType                                                                     \
    CFUUIDGetConstantUUIDWithBytes(kCFAllocatorDefault, 0x12, 0xA1, 0xDC, 0xCF, 0xCF, 0x7A,  \
                                   0x47, 0x75, 0xBE, 0xE5, 0x9C, 0x43, 0x19, 0xF4, 0xCD, 0x2B)
#define kAppleHPMLibInterface                                                                \
    CFUUIDGetConstantUUIDWithBytes(kCFAllocatorDefault, 0xC1, 0x3A, 0xCD, 0xD9, 0x20, 0x9E,  \
                                   0x4B, 0x01, 0xB7, 0xBE, 0xE0, 0x5C, 0xD8, 0x83, 0xC7, 0xB1)

typedef struct {
    IUNKNOWN_C_GUTS;
    uint16_t field_20;
    uint16_t field_22;
    IOReturn (*Read)(void *, uint64_t chipAddr, uint8_t dataAddr, void *buffer, uint64_t maxLen,
                     uint32_t flags, uint64_t *readLen);
    IOReturn (*Write)(void *, uint64_t chipAddr, uint8_t dataAddr, const void *buffer,
                      uint64_t len, uint32_t flags);
    IOReturn (*Command)(void *, uint64_t chipAddr, uint32_t cmd, uint32_t flags);
    IOReturn (*field_40)(void);
    IOReturn (*field_48)(void);
    IOReturn (*field_50)(void);
} AppleHPMLib;

/* ---- registers / commands ----------------------------------------------- */

enum {
    REG_MODE = 0x03,    /* 4-char firmware mode, e.g. "APP " or "DBMa" */
    REG_CMD_DATA = 0x09,
    REG_CONN = 0x3f,    /* bit0 = connected, bit1 = we are sink */
    REG_RX_VDM = 0x4d,  /* last received VDM: [seq][hdr32][...] */
};

#define FOURCC(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (uint32_t)(d))
#define CMD_LOCK FOURCC('L', 'O', 'C', 'K')
#define CMD_GAID FOURCC('G', 'a', 'i', 'd')
#define CMD_DBMA FOURCC('D', 'B', 'M', 'a')
#define CMD_VDMS FOURCC('V', 'D', 'M', 's')

/* Apple VDM header (SVID 0x05AC, structured, command 0x12) */
#define VDM_HDR 0x05ac8012u
static const uint32_t VDM_DFU[] = {VDM_HDR, 0x106, 0x80010000};
static const uint32_t VDM_REBOOT[] = {VDM_HDR, 0x105, 0x80000000};

static bool g_quiet = false;

typedef struct {
    IOCFPlugInInterface **plugin;
    AppleHPMLib **dev;
    bool inDBMa;
} HPM;

static bool hpm_open(io_service_t svc, HPM *h) {
    memset(h, 0, sizeof(*h));
    SInt32 score;
    IOReturn r = IOCreatePlugInInterfaceForService(svc, kAppleHPMLibType, kIOCFPlugInInterfaceID,
                                                   &h->plugin, &score);
    if (r != kIOReturnSuccess || !h->plugin) {
        if (!g_quiet)
            out("INFO: IOCreatePlugInInterfaceForService failed (0x%08x)\n", r);
        return false;
    }
    HRESULT res = (*h->plugin)->QueryInterface(h->plugin, CFUUIDGetUUIDBytes(kAppleHPMLibInterface),
                                               (LPVOID *)&h->dev);
    if (res != S_OK || !h->dev) {
        out("INFO: QueryInterface failed\n");
        IODestroyPlugInInterface(h->plugin);
        h->plugin = NULL;
        return false;
    }
    return true;
}

static bool hpm_read(HPM *h, uint8_t reg, uint8_t out[64]) {
    uint64_t rlen = 0;
    memset(out, 0, 64);
    return (*h->dev)->Read(h->dev, 0, reg, out, 64, 0, &rlen) == kIOReturnSuccess;
}

/* returns -1 on IOKit error, else low nibble of result (0 = success) */
static int hpm_cmd(HPM *h, uint32_t cmd, const void *args, size_t len) {
    if (len && (*h->dev)->Write(h->dev, 0, REG_CMD_DATA, args, len, 0) != kIOReturnSuccess)
        return -1;
    if ((*h->dev)->Command(h->dev, 0, cmd, 0) != kIOReturnSuccess)
        return -1;
    uint8_t buf[64];
    if (!hpm_read(h, REG_CMD_DATA, buf))
        return -1;
    return buf[0] & 0xf;
}

static void hpm_close(HPM *h) {
    if (!h->plugin)
        return;
    if (h->inDBMa) {
        uint8_t off = 0;
        hpm_cmd(h, CMD_DBMA, &off, 1);
    }
    if (h->dev)
        (*h->dev)->Release(h->dev);
    IODestroyPlugInInterface(h->plugin);
    h->plugin = NULL;
}

static void mode_string(HPM *h, char out[5]) {
    uint8_t b[64];
    memset(out, 0, 5);
    if (hpm_read(h, REG_MODE, b))
        memcpy(out, b, 4);
}

/* ---- helpers ------------------------------------------------------------- */

static uint32_t unlock_key(void) {
    io_service_t pe = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPlatformExpertDevice"));
    io_name_t name = {0};
    if (pe) {
        IORegistryEntryGetName(pe, name);
        IOObjectRelease(pe);
    }
    return ((uint32_t)(uint8_t)name[0] << 24) | ((uint32_t)(uint8_t)name[1] << 16) |
           ((uint32_t)(uint8_t)name[2] << 8) | (uint32_t)(uint8_t)name[3];
}

static int32_t int_prop(io_registry_entry_t e, CFStringRef key, int32_t dflt) {
    int32_t v = dflt;
    CFTypeRef p = IORegistryEntryCreateCFProperty(e, key, kCFAllocatorDefault, 0);
    if (p) {
        if (CFGetTypeID(p) == CFNumberGetTypeID())
            CFNumberGetValue((CFNumberRef)p, kCFNumberSInt32Type, &v);
        CFRelease(p);
    }
    return v;
}

/* Walk the service subtree under the port controller to get the port's name
 * ("Port-USB-C@1", "Port-MagSafe 3@1"), whether the partner on the other end
 * speaks Apple VDMs (an AppleUVDM protocol node is published) and, if so, the
 * product name that node reports for the partner (e.g. "iPad"; may be empty). */
static void describe_port(io_service_t svc, char *portName, size_t n, bool *appleVDM,
                          char *product, size_t pn) {
    *appleVDM = false;
    product[0] = 0;
    snprintf(portName, n, "?");
    io_iterator_t it = 0;
    if (IORegistryEntryCreateIterator(svc, kIOServicePlane, kIORegistryIterateRecursively, &it) !=
        kIOReturnSuccess)
        return;
    io_registry_entry_t e;
    bool gotName = false;
    while ((e = IOIteratorNext(it))) {
        io_name_t cls = {0}, nm = {0};
        IOObjectGetClass(e, cls);
        if (!gotName && strncmp(cls, "AppleHPMInterface", 17) == 0) {
            io_name_t loc = {0};
            IORegistryEntryGetName(e, nm);
            IORegistryEntryGetLocationInPlane(e, kIOServicePlane, loc);
            snprintf(portName, n, "%s%s%s", nm, loc[0] ? "@" : "", loc);
            gotName = true;
        }
        if (strcmp(cls, "IOPortTransportProtocolAppleUVDM") == 0) {
            *appleVDM = true;
            CFTypeRef pr = IORegistryEntryCreateCFProperty(e, CFSTR("Product"), kCFAllocatorDefault, 0);
            if (pr) {
                if (CFGetTypeID(pr) == CFStringGetTypeID() &&
                    !CFStringGetCString((CFStringRef)pr, product, (CFIndex)pn, kCFStringEncodingUTF8))
                    product[0] = 0;
                CFRelease(pr);
            }
            /* keep it printable and free of our '|' separator */
            for (char *c = product; *c; c++)
                if ((unsigned char)*c < 0x20 || *c == '|')
                    *c = ' ';
        }
        IOObjectRelease(e);
    }
    IOObjectRelease(it);
}

typedef struct {
    io_service_t svc;
    int32_t rid;
    char name[64];
    bool appleVDM;
    bool isMagSafe;
    char product[64];
} Port;

static int list_ports(Port *ports, int max) {
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPM"), &it) !=
        kIOReturnSuccess)
        return 0;
    int n = 0;
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        if (n >= max) {
            IOObjectRelease(s);
            continue;
        }
        Port *p = &ports[n++];
        p->svc = s;
        p->rid = int_prop(s, CFSTR("RID"), -1);
        describe_port(s, p->name, sizeof p->name, &p->appleVDM, p->product, sizeof p->product);
        p->isMagSafe = strstr(p->name, "MagSafe") != NULL;
    }
    IOObjectRelease(it);
    return n;
}

/* Port selection shared by `detect` and `dfu`, so the port the app shows is
 * the port that gets used: USB-C (never MagSafe) ports whose partner speaks
 * Apple VDMs, RID 0 first (macvdmtool's default), then in registry order.
 * `requireConnected` additionally checks the controller's connection bit,
 * which needs root. Returns an index into `ports`, or -1. */
static int pick_port(Port *ports, int n, bool requireConnected) {
    for (int pass = 0; pass < 2; pass++) {
        for (int i = 0; i < n; i++) {
            Port *p = &ports[i];
            if (p->isMagSafe || !p->appleVDM || (pass == 0) != (p->rid == 0))
                continue;
            if (!requireConnected)
                return i;
            HPM h;
            if (!hpm_open(p->svc, &h))
                continue;
            uint8_t b[64];
            bool connected = hpm_read(&h, REG_CONN, b) && (b[0] & 1);
            hpm_close(&h);
            if (connected)
                return i;
        }
    }
    return -1;
}

/* ---- the actual work ----------------------------------------------------- */

static bool enter_dbma(HPM *h) {
    char mode[5];
    mode_string(h, mode);
    if (strcmp(mode, "DBMa") == 0)
        return true;

    uint32_t key = unlock_key(); /* little-endian on the wire, like macvdmtool */
    if (hpm_cmd(h, CMD_LOCK, &key, 4) != 0) {
        if (hpm_cmd(h, CMD_GAID, NULL, 0) != 0 || hpm_cmd(h, CMD_LOCK, &key, 4) != 0) {
            out("ERR: Could not unlock the USB-C port controller.\n");
            return false;
        }
    }
    uint8_t on = 1;
    /* From here on, always try to leave debug mode again on close. */
    h->inDBMa = true;
    if (hpm_cmd(h, CMD_DBMA, &on, 1) != 0) {
        out("ERR: Could not enter debug mode on the port controller.\n");
        return false;
    }
    mode_string(h, mode);
    if (strcmp(mode, "DBMa") != 0) {
        out("ERR: Port controller did not enter debug mode (mode \"%s\").\n", mode);
        return false;
    }
    return true;
}

static bool send_vdm(HPM *h, const uint32_t *vdm, size_t words) {
    if (words == 0 || words > 7) /* PD messages carry at most 7 data objects */
        return false;
    uint8_t rx[64];
    if (!hpm_read(h, REG_RX_VDM, rx))
        return false;
    uint8_t seq = rx[0];

    uint8_t args[1 + 4 * 7];
    args[0] = (uint8_t)((3 << 4) | words);
    memcpy(&args[1], vdm, 4 * words);
    if (hpm_cmd(h, CMD_VDMS, args, 1 + 4 * words) != 0) {
        out("ERR: Port controller refused to send the message.\n");
        return false;
    }
    for (int i = 0; i < 50; i++) {
        if (!hpm_read(h, REG_RX_VDM, rx))
            return false;
        if (rx[0] != seq) {
            uint32_t hdr;
            memcpy(&hdr, &rx[1], 4);
            if (hdr == (vdm[0] | 0x40))
                return true; /* ACK */
            out("ERR: Target rejected the request (reply 0x%08x).\n", hdr);
            return false;
        }
        usleep(20000);
    }
    out("ERR: No reply from the connected device. Is it an Apple Silicon Mac (on its DFU port) or a USB-C iPad?\n");
    return false;
}

/* Read-only, works without root: is an Apple device on a USB-C port? */
static int cmd_detect(void) {
    g_quiet = true;
    Port ports[16];
    int n = list_ports(ports, 16);
    int i = pick_port(ports, n, false);
    if (n == 0)
        out("ERR: No USB-C port controllers found (Apple Silicon host required).\n");
    else if (i < 0)
        out("ERR: No Apple device connected.\n");
    else
        out("OK: %s|%s\n", ports[i].name, ports[i].product);
    for (int k = 0; k < n; k++)
        IOObjectRelease(ports[k].svc);
    return i < 0;
}

static int cmd_status(void) {
    g_quiet = geteuid() != 0;
    Port ports[16];
    int n = list_ports(ports, 16);
    if (n == 0) {
        out("ERR: No USB-C port controllers found (Apple Silicon host required).\n");
        return 1;
    }
    for (int i = 0; i < n; i++) {
        Port *p = &ports[i];
        HPM h;
        const char *conn = g_quiet ? "(run as root)" : "unknown";
        char mode[5] = "?";
        if (hpm_open(p->svc, &h)) {
            uint8_t b[64];
            if (hpm_read(&h, REG_CONN, b))
                conn = (b[0] & 1) ? ((b[0] & 2) ? "connected (we are sink)" : "connected (we are source)")
                                  : "nothing connected";
            mode_string(&h, mode);
            hpm_close(&h);
        }
        out("INFO: RID %d  %-18s %-26s mode=%-4s %s\n", p->rid, p->name, conn, mode,
               p->appleVDM ? "[Apple device]" : "");
        IOObjectRelease(p->svc);
    }
    return 0;
}

static int cmd_vdm(const uint32_t *vdm, size_t words, const char *what) {
    if (geteuid() != 0) {
        out("ERR: Must run as root.\n");
        return 1;
    }
    Port ports[16];
    int n = list_ports(ports, 16);
    if (n == 0) {
        out("ERR: No USB-C port controllers found (Apple Silicon host required).\n");
        return 1;
    }

    /* Don't let SIGINT/SIGTERM/SIGHUP stop us between entering and leaving
     * the controller's debug mode. (SIGKILL can't be blocked.) */
    sigset_t block, prev;
    sigemptyset(&block);
    sigaddset(&block, SIGINT);
    sigaddset(&block, SIGTERM);
    sigaddset(&block, SIGHUP);
    sigaddset(&block, SIGQUIT);
    sigprocmask(SIG_BLOCK, &block, &prev);

    int chosen = pick_port(ports, n, true);

    int rc = 1;
    if (chosen < 0) {
        out("ERR: No Apple device found on any USB-C port. Connect the target Mac's DFU port (or the iPad's USB-C port) "
               "with a USB-C cable and try again.\n");
    } else {
        Port *p = &ports[chosen];
        out("INFO: Using %s (RID %d)\n", p->name, p->rid);
        HPM h;
        if (hpm_open(p->svc, &h)) {
            if (enter_dbma(&h) && send_vdm(&h, vdm, words)) {
                out("OK: %s (via %s)\n", what, p->name);
                rc = 0;
            }
            hpm_close(&h);
        } else {
            out("ERR: Could not open the port controller.\n");
        }
    }
    for (int i = 0; i < n; i++)
        IOObjectRelease(ports[i].svc);
    sigprocmask(SIG_SETMASK, &prev, NULL);
    return rc;
}

int dfu_helper_run(const char *c, dfu_sink_fn sink, void *ctx) {
    g_sink = sink;
    g_sink_ctx = ctx;
    int rc = 2;
    if (strcmp(c, "detect") == 0)
        rc = cmd_detect();
    else if (strcmp(c, "status") == 0)
        rc = cmd_status();
    else if (strcmp(c, "dfu") == 0)
        rc = cmd_vdm(VDM_DFU, 3, "Target is rebooting into DFU mode.");
    else if (strcmp(c, "reboot") == 0)
        rc = cmd_vdm(VDM_REBOOT, 3, "Target is rebooting.");
    else
        out("ERR: Unknown command.\n");
    g_sink = NULL;
    g_sink_ctx = NULL;
    return rc;
}

#ifndef DFU_HELPER_NO_MAIN
int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc < 2) {
        fprintf(stderr, "usage: %s detect|status|dfu|reboot\n", argc > 0 ? argv[0] : "dfu-helper");
        return 2;
    }
    return dfu_helper_run(argv[1], NULL, NULL);
}
#endif
