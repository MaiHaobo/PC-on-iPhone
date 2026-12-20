// SPDX-License-Identifier: Apache-2.0
//
// C interface of JITPairing/ (libpoi_rppairing.a), the on-device remote
// pairing bridge (iOS 27+). See JITPairing/src/lib.rs.

#ifndef POI_RPPPAIRING_H
#define POI_RPPPAIRING_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PoiPairing PoiPairing;
typedef void (*PoiRPPairingPinCallback)(const char *pin, void *context);

/* Starts a pairing session with a fresh host identity and a listener on all
   IPv4 interfaces. NULL on failure, with *error set (release with
   poi_rppairing_string_free). */
PoiPairing *poi_rppairing_new(const char *name, char **error);

/* TCP port the phone connects to (host byte order). */
uint16_t poi_rppairing_port(const PoiPairing *session);

/* Bonjour service instance name to advertise; owned by the session. */
const char *poi_rppairing_service_name(const PoiPairing *session);

/* TXT records to advertise with the service; owned by the session. */
size_t poi_rppairing_txt_count(const PoiPairing *session);
const char *poi_rppairing_txt_key(const PoiPairing *session, size_t index);
const char *poi_rppairing_txt_value(const PoiPairing *session, size_t index);

/* Blocks until the phone pairs (0), fails (1, *error set) or is cancelled (2).
   On success *out_plist / *out_len hold the RPPairing plist (release with
   poi_rppairing_bytes_free) and *out_device_name the phone's name (release
   with poi_rppairing_string_free). Call at most once per session. */
int32_t poi_rppairing_accept(const PoiPairing *session,
                             PoiRPPairingPinCallback pin_callback, void *pin_context,
                             uint8_t **out_plist, size_t *out_len,
                             char **out_device_name, char **error);

/* Ends a running or future accept with result 2. Any thread. */
void poi_rppairing_cancel(const PoiPairing *session);

/* Only after accept has returned (or was never called). */
void poi_rppairing_free(PoiPairing *session);
void poi_rppairing_bytes_free(uint8_t *bytes, size_t len);
void poi_rppairing_string_free(char *string);

#ifdef __cplusplus
}
#endif

#endif /* POI_RPPPAIRING_H */
