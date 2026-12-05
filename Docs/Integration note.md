# Integration note: a per-instance desktop helper for multipassd

Milestone 6 of the PoC spec. No code. Statements marked *(not tested)* are design, not findings.

## The shape

`multipassd` stays the authority for instances: database, images, cloud-init, networking, SSH,
mounts. It stops creating the `VZVirtualMachine` for instances that want a desktop. For those it
asks a **helper**, one process per instance, running in the user's GUI session. The helper is
the PoC app: it owns the `VZVirtualMachine` and the `VZVirtualMachineView`, because the
framework requires both in one process and a root LaunchDaemon has no window session.

Headless instances stay in the daemon as today. Desktop mode is a per-instance choice, and
changing it needs a stop and a start.

## Lifecycle

1. **Launch.** The daemon cannot open a window, and its gRPC socket cannot carry file
   descriptors. Install the helper as a LaunchAgent with a Mach service, so launchd starts it
   in the user's session on demand. The `multipass` client, which already runs as the user,
   triggers it for `multipass start`; the helper then connects to a Mach service of the daemon
   over XPC. *(not tested)*
2. **Start.** The daemon sends the instance description over XPC: CPUs, memory, MAC address,
   the disk, cloud-init ISO and EFI store, and the network file descriptor. The helper builds
   the configuration (the PoC's `VMConfig`) and starts the VM.
3. **Run.** The daemon's `VirtualMachine` object becomes a proxy. Start, stop, suspend and
   state queries go to the helper; the helper reports state changes from
   `VZVirtualMachineDelegate`. SSH, `exec` and mounts are unchanged, because the guest is on
   the same vmnet network as before.
4. **Stop.** `requestStop`, then a forced stop after a timeout. The PoC saw GNOME ignore the
   power button once with a user logged in, so the guest agent should offer a real shutdown
   request over vsock.
5. **Helper exit or crash.** The VM dies with the helper. The daemon sees the XPC connection
   drop, marks the instance stopped and tears down its network relay.

Consequences to accept:

- A desktop instance lives inside a login session. It cannot start at boot, and logging out
  stops it.
- Closing the window must not mean "power off" in the product. It should hide the window and
  leave the VM running, with an explicit stop.
- The daemon is system-wide and the helper belongs to one user. The instance's window is only
  available to the user who started it.

## Files

The helper cannot open instance files where they are: they are under `/var/root`, readable by
root only (milestone 5). `VZDiskImageStorageDeviceAttachment` and `VZEFIVariableStore` take a
path, not a file descriptor, so passing descriptors is not a direct option. Two ways out:

- Give desktop instances a directory the user can read and write. Simplest, and the PoC
  already works this way.
- Have the daemon open the files and the helper use `/dev/fd/N` paths. *(not tested, and it
  may not work for ASIF images)*

The disk needs no conversion. The framework opens Multipass's ASIF images directly.

## Network: passing the vmnet file handle

Today (`applevz_vmnet.mm`) the daemon starts a vmnet interface, creates a
`socketpair(AF_UNIX, SOCK_DGRAM)`, runs a relay between vmnet and one end, and gives the other
end to `VZFileHandleNetworkDeviceAttachment` in the same process.

With a helper, only the last step moves:

1. The daemon starts the vmnet interface and the relay as now. This must stay in the daemon:
   it runs as root, and vmnet otherwise needs the restricted `com.apple.vm.networking`
   entitlement.
2. The daemon sends the VM end of the socket pair to the helper as an XPC file descriptor
   (`xpc_fd_create`), with the MAC address.
3. The helper wraps it in an `NSFileHandle` and builds
   `VZFileHandleNetworkDeviceAttachment(fileHandle:)`. One datagram is one Ethernet frame. The
   helper needs no network entitlement.

Details that matter:

- A datagram socket pair gives no end-of-file. The daemon must tie the relay's life to the
  XPC connection, not to the socket.
- The relay must outlive the attachment, as the current `VmnetRelayHandle` comment says.
- On a helper restart the daemon can keep the vmnet interface and hand out a new socket pair,
  so the guest keeps its address.
- The socket buffer sizes set by the daemon today should be kept, and the attachment's
  `maximumTransmissionUnit` set to match vmnet.

The PoC used `VZNATNetworkDeviceAttachment` and did not pass a descriptor between processes.
*(not tested)*

## Signing and entitlements

| Item | Requirement |
| --- | --- |
| Helper | `com.apple.security.virtualization`. `multipassd` gets it today in `sign-and-notarize.sh`; the helper needs the same |
| Microphone | With the hardened runtime, `com.apple.security.device.audio-input`, and `NSMicrophoneUsageDescription` in `Info.plist`. The PoC is not hardened and needed only the usage string |
| Bundle | The helper must be an `.app` with a fixed bundle identifier and a Developer ID signature, so that permission grants (microphone) stay attached to it across updates |
| Daemon | No change. It keeps `com.apple.security.virtualization` for headless instances |
| vmnet | No entitlement on either side: the daemon is root, the helper only reads and writes a socket |
| Trust | Each side should check the other's code signature (team and identifier) on the XPC connection before sending or accepting descriptors |
| Packaging | Add a signing rule for the helper in `sign-and-notarize.sh`. That script signs every `.app` in a last pass with generic entitlements, which would remove the helper's. The helper needs its own pass after that one, or an exclusion |
| Notarization | The existing flow applies. The PoC is signed ad hoc and not notarized |

## What the PoC settles, and what it leaves open

Settled:

- The view shows a VM created on a private dispatch queue, which is how the daemon's bridge
  creates VMs. Tested once with the copied Multipass instance: the console appeared. Input and
  resize were not tried in that mode. The view itself is used from the main thread.
- A stock Multipass instance shows its console with no guest change.
- A vsock guest channel works and can carry shutdown requests and the display scale.

Open:

- File access for the helper (above).
- Passing the vmnet descriptor over XPC.
- Launch through a LaunchAgent, and mutual signature checks.
- Suspend and resume of a VM with a display.
- Whether Multipass's Flutter GUI opens the helper's window or embeds nothing and just
  triggers it.
