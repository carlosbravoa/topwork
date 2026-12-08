-- WirePlumber rule for the virtio sound card of Apple's Virtualization framework.
--
-- The card has playback and capture on separate PCM devices (hw:0,0 and hw:0,1). The standard
-- profiles only look at device 0, so they find no microphone. "Pro Audio" exposes both.
table.insert(alsa_monitor.rules, {
  matches = { { { "device.nick", "equals", "VirtIO SoundCard" } } },
  apply_properties = { ["device.profile"] = "pro-audio" },
})
