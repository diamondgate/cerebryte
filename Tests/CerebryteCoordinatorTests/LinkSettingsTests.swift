import CerebryteProtocol
import Testing

@testable import CerebryteSessionServer

// The coordinator's limits on its gateway links and their routed sessions (docs/spec/link.md, "Limits"; the limits
// decided on #50), each a `serve` setting with a range.

@Test(.timeLimit(.minutes(1))) func theLinkSettingsHaveTheirDecidedDefaultsAndRanges() throws {
  let frame = Int64(LinkMessage.maximumCount)
  #expect(
    LinkSettings.settings.map(\.name) == [
      "link_exchanges_in_flight", "link_queued_bytes", "routed_frames_per_second",
      "routed_session_bytes_in_flight", "routed_frames_refused_alert_threshold",
      "routed_frames_refused_alert_window_seconds", "link_exchange_seconds", "link_sign_in_seconds",
    ])
  #expect(
    LinkSettings.settings.map(\.range) == [
      8...1_024, 8_388_608...536_870_912, 4...256, frame...(4 * frame), 10...10_000, 60...3_600, 30...300,
      1...60,
    ])
  let defaults = LinkSettings()
  #expect(
    LinkSettings.settings.map { defaults[keyPath: $0.keyPath] } == [
      64, 33_554_432, 16, frame, 100, 300, 60, 10,
    ])
  #expect(defaults.values.allSatisfy { $0.value == $0.standard })
  try defaults.validate()
}

@Test(.timeLimit(.minutes(1)), arguments: LinkSettings.settings)
func aLinkSettingOutOfRangeIsRefused(setting: LinkSettings.Setting) throws {
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    var settings = LinkSettings()
    settings[keyPath: setting.keyPath] = value
    try settings.validate()
  }
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    var settings = LinkSettings()
    settings[keyPath: setting.keyPath] = value
    #expect(throws: LinkSettings.OutOfRange(name: setting.name, value: value, range: setting.range)) {
      try settings.validate()
    }
  }
}

/// What the coordinator logs as `coordinator_setting_changed` at start: each setting with its value and default.
@Test(.timeLimit(.minutes(1))) func aChangedLinkSettingIsGivenWithItsDefault() {
  var settings = LinkSettings()
  settings.routedFramesPerSecond = 32
  let changed = settings.values.filter { $0.value != $0.standard }
  #expect(changed.map(\.name) == ["routed_frames_per_second"])
  #expect(changed.map(\.value) == [32])
  #expect(changed.map(\.standard) == [16])
}
