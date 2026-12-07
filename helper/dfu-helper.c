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
 * output routed through a sink so the code can also be linked into dfu-daemon;
 * names every connected device and only sends DFU to supported ones.
 *
 * Usage:
 *   dfu-helper detect        print "<port>|<name>" for the device dfu would use (no root)
 *   dfu-helper list          every device on a USB-C port, with name and support (no root)
 *   dfu-helper status        list USB-C ports and what is connected (read-only)
 *   dfu-helper check-dfu|check-reboot [port]  which device dfu / reboot would use (no root)
 *   dfu-helper dfu [port]    reboot the connected Mac or iPad into DFU (needs root)
 *   dfu-helper reboot [port] reboot it normally, e.g. out of DFU      (needs root)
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

typedef enum { SUPPORT_UNKNOWN = 0, SUPPORT_YES, SUPPORT_NO } Support;

typedef struct {
    io_service_t svc;
    int32_t rid;
    char name[64];        /* "Port-USB-C@1" */
    bool isMagSafe;
    bool appleVDM;        /* partner speaks Apple VDMs (an AppleUVDM node is published) */
    char product[64];     /* product name the AppleUVDM node reports, e.g. "iPad", "Studio Display" */
    char tbVendor[64];    /* Thunderbolt/USB4 identity, e.g. "Apple" / "Studio Display" */
    char tbModel[64];
    int32_t pdVendor;     /* USB-PD Discover Identity (SOP): vendor ID, -1 if unknown */
    int hostCapable;      /* ID header bit 31 "USB communications capable as host": 1, 0, -1 unknown */
    io_string_t ifacePath;/* IOService path of the port's AppleHPMInterface entry */
    char usbName[64];     /* name of an Apple USB device on this port, e.g. "iPad" */
    bool inDFU;           /* an "Apple Mobile Device (DFU Mode)" (05AC:1227) is on this port */
    char chip[16];        /* its CPID, e.g. "8103" */
    char ecid[24];        /* its ECID as hex, e.g. "1A2B3C4D5E6F", for Apple Configurator */
    bool inRecovery;      /* an Apple device in recovery mode (USB 05AC:1280-1283) is on this port */
    char serial[32];      /* its serial number, when the recovery USB serial string carries one */
    char label[80];       /* best name for the device on this port, "" if nothing is connected */
    Support support;      /* can DFU Button put it into DFU mode? */
    const char *why;      /* short reason when support == SUPPORT_NO */
} Port;

/* Copies a CFString into buf as printable UTF-8 without our '|' separator, trimmed. */
static void cf_string(CFTypeRef v, char *buf, size_t n) {
    buf[0] = 0;
    if (!v || CFGetTypeID(v) != CFStringGetTypeID() ||
        !CFStringGetCString((CFStringRef)v, buf, (CFIndex)n, kCFStringEncodingUTF8)) {
        buf[0] = 0;
        return;
    }
    for (char *c = buf; *c; c++)
        if ((unsigned char)*c < 0x20 || *c == '|')
            *c = ' ';
    size_t len = strlen(buf);
    while (len && buf[len - 1] == ' ')
        buf[--len] = 0;
    char *start = buf;
    while (*start == ' ')
        start++;
    if (start != buf)
        memmove(buf, start, strlen(start) + 1);
}

static bool contains_ci(const char *hay, const char *needle) {
    return hay[0] && strcasestr(hay, needle) != NULL;
}

/* Walks the service subtree under the port controller: the port's name
 * ("Port-USB-C@1"), whether the partner speaks Apple VDMs and what it calls
 * itself, its Thunderbolt identity, and its USB-PD identity header. */
static void describe_port(Port *p) {
    p->appleVDM = false;
    p->product[0] = p->tbVendor[0] = p->tbModel[0] = 0;
    p->pdVendor = -1;
    p->hostCapable = -1;
    snprintf(p->name, sizeof p->name, "?");

    io_iterator_t it = 0;
    if (IORegistryEntryCreateIterator(p->svc, kIOServicePlane, kIORegistryIterateRecursively, &it) !=
        kIOReturnSuccess)
        return;
    io_registry_entry_t e;
    bool gotName = false;
    while ((e = IOIteratorNext(it))) {
        io_name_t cls = {0};
        IOObjectGetClass(e, cls);
        if (!gotName && strncmp(cls, "AppleHPMInterface", 17) == 0) {
            io_name_t nm = {0}, loc = {0};
            IORegistryEntryGetName(e, nm);
            IORegistryEntryGetLocationInPlane(e, kIOServicePlane, loc);
            snprintf(p->name, sizeof p->name, "%s%s%s", nm, loc[0] ? "@" : "", loc);
            if (IORegistryEntryGetPath(e, kIOServicePlane, p->ifacePath) != kIOReturnSuccess)
                p->ifacePath[0] = 0;
            gotName = true;
        }
        if (strcmp(cls, "IOPortTransportProtocolAppleUVDM") == 0) {
            p->appleVDM = true;
            CFTypeRef pr = IORegistryEntryCreateCFProperty(e, CFSTR("Product"), kCFAllocatorDefault, 0);
            cf_string(pr, p->product, sizeof p->product);
            if (pr)
                CFRelease(pr);
        }
        CFTypeRef md = IORegistryEntryCreateCFProperty(e, CFSTR("Metadata"), kCFAllocatorDefault, 0);
        if (md && CFGetTypeID(md) == CFDictionaryGetTypeID()) {
            CFDictionaryRef d = md;
            /* Thunderbolt / USB4 router identity */
            CFTypeRef model = CFDictionaryGetValue(d, CFSTR("Device Model Name"));
            if (model && !p->tbModel[0]) {
                cf_string(model, p->tbModel, sizeof p->tbModel);
                cf_string(CFDictionaryGetValue(d, CFSTR("Device Vendor Name")), p->tbVendor, sizeof p->tbVendor);
            }
            /* USB-PD Discover Identity of the port partner (SOP, not the cable's SOP') */
            if (strcmp(cls, "IOPortTransportComponentCCUSBPDSOP") == 0) {
                CFTypeRef vid = CFDictionaryGetValue(d, CFSTR("Vendor ID"));
                if (vid && CFGetTypeID(vid) == CFNumberGetTypeID())
                    CFNumberGetValue(vid, kCFNumberSInt32Type, &p->pdVendor);
                CFTypeRef vdos = CFDictionaryGetValue(d, CFSTR("VDOs"));
                if (vdos && CFGetTypeID(vdos) == CFArrayGetTypeID() && CFArrayGetCount(vdos) > 0) {
                    CFTypeRef hdr = CFArrayGetValueAtIndex(vdos, 0);
                    if (CFGetTypeID(hdr) == CFDataGetTypeID() && CFDataGetLength(hdr) >= 4) {
                        uint32_t idh;
                        memcpy(&idh, CFDataGetBytePtr(hdr), 4);   /* little-endian */
                        p->hostCapable = (idh >> 31) & 1;
                    }
                }
            }
        }
        if (md)
            CFRelease(md);
        IOObjectRelease(e);
    }
    IOObjectRelease(it);
}

/* Names the port's device and decides whether it's supported. Runs after
 * attach_usb(), so the USB name and DFU state are known. */
static void classify_port(Port *p) {
    /* Best label: what the device calls itself, then its USB name, then its
     * Thunderbolt identity, then a generic name. */
    if (p->product[0])
        snprintf(p->label, sizeof p->label, "%s", p->product);
    else if (p->usbName[0])
        snprintf(p->label, sizeof p->label, "%s", p->usbName);
    else if (p->tbModel[0])
        snprintf(p->label, sizeof p->label, "%s%s%s",
                 (p->tbVendor[0] && strcasecmp(p->tbVendor, "Apple") != 0) ? p->tbVendor : "",
                 (p->tbVendor[0] && strcasecmp(p->tbVendor, "Apple") != 0) ? " " : "", p->tbModel);
    else if (p->appleVDM || p->pdVendor == 0x05AC || p->inDFU || p->inRecovery)
        snprintf(p->label, sizeof p->label, "Apple device");
    else if (p->pdVendor > 0)
        snprintf(p->label, sizeof p->label, "USB-C device");
    else
        p->label[0] = 0;   /* nothing connected (or nothing that identifies itself) */

    /* Supported = an Apple Silicon Mac or USB-C iPad (or iPhone): an Apple VDM
     * partner that can act as a USB host. Displays, adapters, docks and other
     * accessories are USB devices only (ID header bit 31 clear). */
    p->why = NULL;
    if (!p->label[0] || p->isMagSafe) {
        p->support = SUPPORT_UNKNOWN;
    } else if (p->inDFU || p->inRecovery) {
        p->support = SUPPORT_YES;   /* in DFU or recovery, so it's a DFU-capable device */
    } else if (!p->appleVDM) {
        p->support = SUPPORT_NO;
        p->why = "not an Apple Mac or iPad";
    } else if (p->hostCapable == 0) {
        p->support = SUPPORT_NO;
        p->why = "accessories can't be put into DFU mode";
    } else if (contains_ci(p->label, "display") || contains_ci(p->label, "adapter") ||
               contains_ci(p->label, "dock") || contains_ci(p->label, "hub") || contains_ci(p->label, "cable")) {
        p->support = SUPPORT_NO;
        p->why = "accessories can't be put into DFU mode";
    } else {
        p->support = SUPPORT_YES;
    }
}

/* DFU-mode devices that couldn't be linked to a USB-C port (filled by list_ports). */
static char g_unmappedDFU[4][16];
static char g_unmappedECID[4][24];
static int g_nUnmappedDFU = 0;

/* Links Apple USB devices to their USB-C port. Each USB controller port entry
 * (e.g. "usb-drd0-port-hs") carries a "UsbIOPort" property with the IOService
 * path of the USB-C port it serves; a USB device sits below that entry. */
static void attach_usb(Port *ports, int n) {
    g_nUnmappedDFU = 0;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) !=
        kIOReturnSuccess)
        return;
    io_service_t d;
    while ((d = IOIteratorNext(it))) {
        if (int_prop(d, CFSTR("idVendor"), -1) != 0x05AC) {
            IOObjectRelease(d);
            continue;
        }
        int32_t pid = int_prop(d, CFSTR("idProduct"), -1);
        bool dfu = pid == 0x1227;                       /* "Apple Mobile Device (DFU Mode)" */
        bool recovery = pid >= 0x1280 && pid <= 0x1283; /* "Apple Mobile Device (Recovery Mode)" */

        /* Walk up to the controller port entry that names our USB-C port. */
        char usbPort[sizeof(io_string_t)] = "";
        io_registry_entry_t cur = d;
        IOObjectRetain(cur);
        for (int depth = 0; depth < 16 && cur; depth++) {
            CFTypeRef v = IORegistryEntryCreateCFProperty(cur, CFSTR("UsbIOPort"), kCFAllocatorDefault, 0);
            if (v) {
                if (CFGetTypeID(v) == CFStringGetTypeID() &&
                    !CFStringGetCString(v, usbPort, sizeof usbPort, kCFStringEncodingUTF8))
                    usbPort[0] = 0;
                CFRelease(v);
            }
            if (usbPort[0])
                break;
            io_registry_entry_t parent = 0;
            kern_return_t kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
            IOObjectRelease(cur);
            cur = kr == KERN_SUCCESS ? parent : 0;
        }
        if (cur)
            IOObjectRelease(cur);

        Port *p = NULL;
        for (int i = 0; i < n && usbPort[0]; i++)
            if (ports[i].ifacePath[0] && strcmp(ports[i].ifacePath, usbPort) == 0)
                p = &ports[i];

        if (dfu || recovery) {
            char serial[256], chip[16] = "", ecid[24] = "", srnm[32] = "";
            CFTypeRef sv = IORegistryEntryCreateCFProperty(d, CFSTR("kUSBSerialNumberString"), kCFAllocatorDefault, 0);
            cf_string(sv, serial, sizeof serial);
            if (sv)
                CFRelease(sv);
            const char *c = strstr(serial, "CPID:");
            if (c && sscanf(c + 5, "%15[0-9A-Fa-f]", chip) != 1)
                chip[0] = 0;
            /* "ECID:000A1B2C3D4E5F60": keep it without leading zeros, as cfgutil shows it. */
            const char *e = strstr(serial, "ECID:");
            if (e && sscanf(e + 5, "%23[0-9A-Fa-f]", ecid) == 1) {
                size_t z = strspn(ecid, "0");
                if (z == strlen(ecid))
                    z = strlen(ecid) - 1;
                memmove(ecid, ecid + z, strlen(ecid + z) + 1);
            } else {
                ecid[0] = 0;
            }
            /* Recovery mode also carries the serial number: "SRNM:[C02XXXXXXXXX]". */
            const char *sn = strstr(serial, "SRNM:[");
            if (sn && sscanf(sn + 6, "%31[0-9A-Za-z]", srnm) != 1)
                srnm[0] = 0;
            if (p) {
                if (dfu)
                    p->inDFU = true;
                else
                    p->inRecovery = true;
                snprintf(p->chip, sizeof p->chip, "%s", chip);
                snprintf(p->ecid, sizeof p->ecid, "%s", ecid);
                snprintf(p->serial, sizeof p->serial, "%s", srnm);
            } else if (dfu && g_nUnmappedDFU < 4) {
                snprintf(g_unmappedECID[g_nUnmappedDFU], sizeof g_unmappedECID[0], "%s", ecid);
                snprintf(g_unmappedDFU[g_nUnmappedDFU++], sizeof g_unmappedDFU[0], "%s", chip);
            }
        } else if (p && !p->usbName[0]) {
            char name[64];
            CFTypeRef nv = IORegistryEntryCreateCFProperty(d, CFSTR("USB Product Name"), kCFAllocatorDefault, 0);
            cf_string(nv, name, sizeof name);
            if (nv)
                CFRelease(nv);
            if (name[0] && !contains_ci(name, "hub"))
                snprintf(p->usbName, sizeof p->usbName, "%s", name);
        }
        IOObjectRelease(d);
    }
    IOObjectRelease(it);
}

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
        memset(p, 0, sizeof *p);
        p->svc = s;
        p->rid = int_prop(s, CFSTR("RID"), -1);
        describe_port(p);
        p->isMagSafe = strstr(p->name, "MagSafe") != NULL;
    }
    IOObjectRelease(it);
    attach_usb(ports, n);
    for (int i = 0; i < n; i++) {
        classify_port(&ports[i]);
        if (ports[i].isMagSafe) {
            ports[i].label[0] = 0;
            ports[i].support = SUPPORT_UNKNOWN;
        }
    }
    return n;
}

/* Port selection shared by `detect`, `list` and `dfu`, so the device the app
 * marks as the target is the one that gets the request: USB-C (never MagSafe)
 * ports with a supported device, RID 0 first (macvdmtool's default), then in
 * registry order. With `anyApple`, unsupported Apple VDM partners qualify too
 * (after supported ones); `reboot` uses that so a device in DFU, whose identity
 * may differ, can always be restarted. `requireConnected` additionally checks
 * the controller's connection bit, which needs root. Returns an index or -1. */
static int pick_port(Port *ports, int n, bool requireConnected, bool anyApple) {
    for (int pass = 0; pass < (anyApple ? 4 : 2); pass++) {
        for (int i = 0; i < n; i++) {
            Port *p = &ports[i];
            bool wantSupported = pass < 2;
            if (p->isMagSafe || !p->appleVDM || (pass % 2 == 0) != (p->rid == 0))
                continue;
            if (wantSupported ? p->support != SUPPORT_YES : p->support == SUPPORT_YES)
                continue;
            if (!anyApple && p->inDFU)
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

/* The first unsupported device that is connected, for error messages. */
static const Port *first_unsupported(const Port *ports, int n) {
    for (int i = 0; i < n; i++)
        if (ports[i].support == SUPPORT_NO)
            return &ports[i];
    return NULL;
}

/* Read-only, works without root: the device `dfu` would use. */
static int cmd_detect(void) {
    g_quiet = true;
    Port ports[16];
    int n = list_ports(ports, 16);
    int i = pick_port(ports, n, false, false);
    const Port *u = first_unsupported(ports, n);
    if (n == 0)
        out("ERR: No USB-C port controllers found (Apple Silicon host required).\n");
    else if (i >= 0)
        out("OK: %s|%s\n", ports[i].name, ports[i].label);
    else if (u)
        out("ERR: %s on %s is not supported: %s.\n", u->label, u->name, u->why);
    else
        out("ERR: No Apple device connected.\n");
    for (int k = 0; k < n; k++)
        IOObjectRelease(ports[k].svc);
    return i < 0;
}

/* Read-only, works without root: every device on a USB-C port, one line each:
 *   DEV: <port>|<label>|supported|unsupported|<reason>|target|dfu|recovery|<chip>|<ecid>|<serial>
 * "target" marks the device `dfu` would use by default, "dfu" a device that is
 * in DFU mode (with its chip ID). A DFU device that can't be linked to a port
 * is reported as "DFU: <chip>|<ecid>". Ends with "OK: <count>". */
static int cmd_list(void) {
    g_quiet = true;
    Port ports[16];
    int n = list_ports(ports, 16);
    int target = pick_port(ports, n, false, false);
    int count = 0;
    for (int i = 0; i < n; i++) {
        const Port *p = &ports[i];
        if (p->label[0]) {
            out("DEV: %s|%s|%s|%s|%s|%s|%s|%s|%s\n", p->name, p->label,
                p->support == SUPPORT_YES ? "supported" : "unsupported",
                p->why ? p->why : "", i == target ? "target" : "",
                p->inDFU ? "dfu" : p->inRecovery ? "recovery" : "", p->chip, p->ecid, p->serial);
            count++;
        }
        IOObjectRelease(p->svc);
    }
    if (n == 0) {
        out("ERR: No USB-C port controllers found (Apple Silicon host required).\n");
        return 1;
    }
    for (int k = 0; k < g_nUnmappedDFU; k++)
        out("DFU: %s|%s\n", g_unmappedDFU[k], g_unmappedECID[k]);
    out("OK: %d\n", count);
    return 0;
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
        char what[200] = "";
        if (p->label[0])
            snprintf(what, sizeof what, "%s%s%s  (pd-vendor %04x, usb-host %s)", p->label,
                     p->support == SUPPORT_YES ? "" : " [not supported]", p->inDFU ? " [in DFU]" : "",
                     p->pdVendor < 0 ? 0 : p->pdVendor,
                     p->hostCapable < 0 ? "?" : p->hostCapable ? "yes" : "no");
        out("INFO: RID %d  %-18s %-26s mode=%-4s %s\n", p->rid, p->name, conn, mode, what);
        IOObjectRelease(p->svc);
    }
    return 0;
}

/* Chooses the port for `dfu` / `reboot`. With `want` (a port name such as
 * "Port-USB-C@2"), that port is validated; otherwise one is picked, and
 * `reboot` refuses to guess when more than one device could be meant.
 * Returns an index or -1 (after printing why). Needs root (connection bit). */
static int choose_port(Port *ports, int n, const char *want, bool isReboot, bool requireConnected) {
    if (want && want[0]) {
        for (int i = 0; i < n; i++) {
            Port *p = &ports[i];
            if (strcmp(p->name, want) != 0)
                continue;
            if (!p->label[0] || p->isMagSafe) {
                out("ERR: Nothing is connected to %s any more.\n", want);
                return -1;
            }
            if (!isReboot && p->support != SUPPORT_YES) {
                out("ERR: %s on %s can't be put into DFU mode (%s).\n", p->label, p->name,
                    p->why ? p->why : "not supported");
                return -1;
            }
            if (!isReboot && p->inDFU) {
                out("ERR: %s on %s is already in DFU mode.\n", p->label, p->name);
                return -1;
            }
            if (isReboot && !p->appleVDM && !p->inDFU && !p->inRecovery) {
                out("ERR: %s on %s isn't an Apple device that can be restarted this way.\n", p->label, p->name);
                return -1;
            }
            return i;
        }
        out("ERR: There is no port named %s.\n", want);
        return -1;
    }

    if (!isReboot) {
        int i = pick_port(ports, n, requireConnected, false);
        const Port *u = first_unsupported(ports, n);
        if (i < 0 && u)
            out("ERR: %s on %s can't be put into DFU mode (%s). Connect an Apple Silicon Mac by its DFU port, "
                "or a USB-C iPad.\n", u->label, u->name, u->why);
        else if (i < 0)
            out("ERR: No Apple device found on any USB-C port. Connect the target Mac's DFU port (or the iPad's "
                "USB-C port) with a USB-C cable and try again.\n");
        return i;
    }

    /* reboot without a port: the one device in DFU, or the only Apple device. */
    int inDFU = -1, nDFU = 0, apple = -1, nApple = 0;
    for (int i = 0; i < n; i++) {
        if (ports[i].isMagSafe)
            continue;
        if (ports[i].inDFU || ports[i].inRecovery) {
            inDFU = i;
            nDFU++;
        }
        if (ports[i].appleVDM || ports[i].inDFU || ports[i].inRecovery) {
            apple = i;
            nApple++;
        }
    }
    if (nDFU == 1 && g_nUnmappedDFU == 0)
        return inDFU;
    if (nApple == 1 && nDFU + g_nUnmappedDFU <= 1)
        return apple;
    if (nApple == 0)
        out("ERR: No Apple device found on any USB-C port.\n");
    else
        out("ERR: More than one device is connected, so it isn't clear which one to restart. Name the port "
            "(e.g. reboot Port-USB-C@1), or disconnect the other devices.\n");
    return -1;
}

static int cmd_vdm(const uint32_t *vdm, size_t words, const char *what, bool isReboot, const char *want) {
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

    int rc = 1;
    int chosen = choose_port(ports, n, want, isReboot, true);
    if (chosen >= 0) {
        Port *p = &ports[chosen];
        out("INFO: Using %s (RID %d)\n", p->name, p->rid);
        HPM h;
        if (hpm_open(p->svc, &h)) {
            uint8_t b[64];
            if (!(hpm_read(&h, REG_CONN, b) && (b[0] & 1))) {
                out("ERR: Nothing is connected to %s any more.\n", p->name);
            } else if (enter_dbma(&h) && send_vdm(&h, vdm, words)) {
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

/* Read-only, works without root: which device `dfu` / `reboot` would use
 * (prints "OK: <port>|<label>"), or why it would refuse. Sends nothing. */
static int cmd_check(const char *verb, const char *want) {
    g_quiet = true;
    bool isReboot = strcmp(verb, "reboot") == 0;
    if (!isReboot && strcmp(verb, "dfu") != 0) {
        out("ERR: Usage: check dfu|reboot [port]\n");
        return 2;
    }
    Port ports[16];
    int n = list_ports(ports, 16);
    int i = choose_port(ports, n, want, isReboot, false);
    if (i >= 0)
        out("OK: %s|%s\n", ports[i].name, ports[i].label);
    for (int k = 0; k < n; k++)
        IOObjectRelease(ports[k].svc);
    return i < 0;
}

int dfu_helper_run(const char *c, const char *port, dfu_sink_fn sink, void *ctx) {
    g_sink = sink;
    g_sink_ctx = ctx;
    int rc = 2;
    if (strcmp(c, "detect") == 0)
        rc = cmd_detect();
    else if (strcmp(c, "list") == 0)
        rc = cmd_list();
    else if (strcmp(c, "check-dfu") == 0)
        rc = cmd_check("dfu", port);
    else if (strcmp(c, "check-reboot") == 0)
        rc = cmd_check("reboot", port);
    else if (strcmp(c, "status") == 0)
        rc = cmd_status();
    else if (strcmp(c, "dfu") == 0)
        rc = cmd_vdm(VDM_DFU, 3, "Target is rebooting into DFU mode.", false, port);
    else if (strcmp(c, "reboot") == 0)
        rc = cmd_vdm(VDM_REBOOT, 3, "Target is rebooting.", true, port);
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
        fprintf(stderr, "usage: %s detect|list|status|check-dfu [port]|check-reboot [port]|dfu [port]|reboot [port]\n", argc > 0 ? argv[0] : "dfu-helper");
        return 2;
    }
    return dfu_helper_run(argv[1], argc > 2 ? argv[2] : NULL, NULL, NULL);
}
#endif
