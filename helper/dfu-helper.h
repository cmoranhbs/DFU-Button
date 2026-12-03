/* SPDX-License-Identifier: Apache-2.0  (see helper/LICENSE-APACHE-2.0) */
#ifndef DFU_HELPER_H
#define DFU_HELPER_H

/* Receives each output line ("OK: …", "ERR: …", "INFO: …", newline included). */
typedef void (*dfu_sink_fn)(const char *line, void *ctx);

/* Runs one command ("detect", "list", "status", "dfu", "reboot"). `port` (may be
 * NULL) names the USB-C port for "dfu" / "reboot", e.g. "Port-USB-C@2". With
 * sink == NULL the output goes to stdout. Returns 0 on success. Not thread-safe:
 * serialize calls. */
int dfu_helper_run(const char *command, const char *port, dfu_sink_fn sink, void *ctx);

#endif
