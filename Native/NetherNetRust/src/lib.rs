//! JESSI's independent NetherNet transport backend.
//!
//! The first milestone is deliberately limited to an iOS cross-compilation probe.
//! No Pumpkin server/gameplay code is linked here: only the interoperable WebRTC
//! transport dependency is used. The C ABI will be expanded after the target
//! build is proven, before any Geyser integration is attempted.

#![deny(unsafe_op_in_unsafe_fn)]

/// ABI version queried by the Objective-C/JNI host before starting the backend.
#[unsafe(no_mangle)]
pub extern "C" fn jessi_nethernet_abi_version() -> u32 {
    1
}
