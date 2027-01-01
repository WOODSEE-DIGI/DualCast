//
//  DualCast-Bridging-Header.h
//  Exposes the vendored NDI C API to Swift.
//

#ifndef DualCast_Bridging_Header_h
#define DualCast_Bridging_Header_h

#import "NDILib.h"
#import "DualCastAudioRingBuffer.h"

// Present in libndi.dylib but omitted from the vendored header.
int NDIlib_recv_get_no_connections(NDIlib_recv_instance_t p_instance,
                                   uint32_t timeout_in_ms);

#endif /* DualCast_Bridging_Header_h */
