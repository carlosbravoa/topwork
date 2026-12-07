import Carbon
import Foundation

/// Spike: the Mac's keyboard layout as an xkb keymap, so that a key types the same
/// character in a Linux window as in a Mac one. The guest compositor hands the keymap to
/// the Linux programs, which translate key codes themselves.
///
/// For every character key the Mac's layout is asked what it types alone, with Shift, with
/// Option and with both; these become the four levels of the key in xkb, with Option as
/// the level-3 key (AltGr). Dead keys become xkb's dead keys.
enum MacKeymap {
    struct Result {
        let name: String
        let text: String
        /// The layout needs Option to type plain ASCII (`@`, `[`, `{`, `\` … on many
        /// European layouts). Then both Option keys must type; otherwise the left one can
        /// stay Alt for the Linux program's shortcuts.
        let optionTypesASCII: Bool
    }

    /// The layout in use, or the one with this input source id
    /// (`com.apple.keylayout.Spanish-ISO`), which need not be enabled.
    static func make(sourceID: String? = nil) -> Result? {
        guard let source = inputSource(sourceID),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        var name = "?"
        if let p = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
            name = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
        }

        var lines: [String] = []
        var withoutOption = Set<Character>()
        var onlyWithOption = Set<Character>()
        data.withUnsafeBytes { raw in
            let layout = raw.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self)
            for (macCode, xkbName) in keys.sorted(by: { $0.key < $1.key }) {
                // Shift is bit 1 and Option bit 3 of the modifier byte UCKeyTranslate takes.
                let levels = [0, 2, 8, 10].map { symbol(layout, macCode, UInt32($0)) }
                for (index, level) in levels.enumerated() {
                    guard let character = level.character, character.isASCII else { continue }
                    if index < 2 { withoutOption.insert(character) } else { onlyWithOption.insert(character) }
                }
                var names = levels.map(\.name)
                // A level the layout leaves empty types what the level below it types.
                if names[1] == "NoSymbol" { names[1] = names[0] }
                if names[2] == "NoSymbol" { names[2] = names[0] }
                if names[3] == "NoSymbol" { names[3] = names[2] }
                let lower = levels[0].character, upper = levels[1].character
                let letters = lower != nil && upper != nil && lower!.isLetter
                    && String(lower!).uppercased() == String(upper!) && lower != upper
                let optionLower = levels[2].character, optionUpper = levels[3].character
                let optionLetters = optionLower != nil && optionUpper != nil && optionLower!.isLetter
                    && String(optionLower!).uppercased() == String(optionUpper!) && optionLower != optionUpper
                // Caps Lock acts on letters only.
                let type = !letters ? "FOUR_LEVEL"
                    : optionLetters ? "FOUR_LEVEL_ALPHABETIC" : "FOUR_LEVEL_SEMIALPHABETIC"
                lines.append("    key <\(xkbName)> { type = \"\(type)\", symbols[Group1] = [ \(names.joined(separator: ", ")) ] };")
            }
        }
        onlyWithOption.subtract(withoutOption)

        let text = """
            xkb_keymap {
              xkb_keycodes { include "evdev+aliases(qwerty)" };
              xkb_types { include "complete" };
              xkb_compat { include "complete" };
              xkb_symbols {
                include "pc+us+inet(evdev)+level3(ralt_switch)"
                name[Group1] = "Mac: \(name)";
            \(lines.joined(separator: "\n"))
              };
            };

            """
        return Result(name: name, text: text, optionTypesASCII: !onlyWithOption.isEmpty)
    }

    private static func inputSource(_ id: String?) -> TISInputSource? {
        guard let id else { return TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() }
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
        return list?.first
    }

    private struct Symbol {
        let name: String
        let character: Character?
    }

    private static func symbol(_ layout: UnsafePointer<UCKeyboardLayout>, _ code: UInt16, _ modifiers: UInt32) -> Symbol {
        func translate(_ options: OptionBits) -> (String, UInt32) {
            var dead: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(
                layout, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                options, &dead, characters.count, &length, &characters)
            guard status == noErr else { return ("", 0) }
            return (String(utf16CodeUnits: characters, count: length), dead)
        }
        let (typed, dead) = translate(0)
        if typed.isEmpty, dead != 0 {
            // A dead key: without dead keys the same call gives the accent itself.
            let (accent, _) = translate(OptionBits(1 << kUCKeyTranslateNoDeadKeysBit))
            if let first = accent.unicodeScalars.first, let name = deadKeys[first.value] {
                return Symbol(name: name, character: nil)
            }
            return Symbol(name: keysym(accent), character: nil)
        }
        return Symbol(name: keysym(typed), character: typed.count == 1 ? typed.first : nil)
    }

    /// xkb takes `U` and the code point in hexadecimal as the name of any character.
    private static func keysym(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 1, let value = scalars.first?.value,
            value >= 0x20, !(0x7f...0x9f).contains(value)
        else { return "NoSymbol" }
        return String(format: "U%04X", value)
    }

    /// The accent a Mac dead key shows, to the xkb dead key.
    private static let deadKeys: [UInt32: String] = [
        0x60: "dead_grave", 0xb4: "dead_acute", 0x27: "dead_acute", 0x5e: "dead_circumflex",
        0x2c6: "dead_circumflex", 0x7e: "dead_tilde", 0x2dc: "dead_tilde", 0xa8: "dead_diaeresis",
        0x22: "dead_diaeresis", 0xb8: "dead_cedilla", 0x2da: "dead_abovering", 0xb0: "dead_abovering",
        0x2c7: "dead_caron", 0x2d8: "dead_breve", 0x2dd: "dead_doubleacute", 0x2db: "dead_ogonek",
        0xaf: "dead_macron", 0x2d9: "dead_abovedot",
    ]

    /// Mac virtual key codes of the character keys, to the names xkb gives the same keys
    /// (by position on the keyboard).
    private static let keys: [UInt16: String] = [
        50: "TLDE", 18: "AE01", 19: "AE02", 20: "AE03", 21: "AE04", 23: "AE05", 22: "AE06",
        26: "AE07", 28: "AE08", 25: "AE09", 29: "AE10", 27: "AE11", 24: "AE12",
        12: "AD01", 13: "AD02", 14: "AD03", 15: "AD04", 17: "AD05", 16: "AD06", 32: "AD07",
        34: "AD08", 31: "AD09", 35: "AD10", 33: "AD11", 30: "AD12", 42: "BKSL",
        0: "AC01", 1: "AC02", 2: "AC03", 3: "AC04", 5: "AC05", 4: "AC06", 38: "AC07",
        40: "AC08", 37: "AC09", 41: "AC10", 39: "AC11",
        6: "AB01", 7: "AB02", 8: "AB03", 9: "AB04", 11: "AB05", 45: "AB06", 46: "AB07",
        43: "AB08", 47: "AB09", 44: "AB10", 10: "LSGT",
    ]
}
