// Read from Logic Pro 13.0 (7801) on its OSC surface, 2026-12-23: the positions of every control were sent and
// Logic's text for it recorded; the texts were the same in all seven circuit types (LB-157, handoff-1223/train-d).
// Channel EQ frequencies and gains, Mix and the side-chain gain: 36 to 176 positions of each read, all on the runs of
// equal steps below. `unread` positions were skipped by Logic during the reading; they are not filled in.
// Written by handoff-1223/train-d/gen.py from those records; change a value only from a new reading.
extension OSCParameterTable {
    static let parameters: [String: [SurfaceParameter]] = [compressor: compressorParameters, channelEQ: channelEQParameters]

    /// A newly inserted plug-in, position by position.
    static let startState: [String: [StartValue]] = [
        compressor: [
            .init(position: 1, name: "CirctTyp", control: 0.0, display: "PltnDigt"),
            .init(position: 2, name: "Thrs", control: 0.6, display: "-20.0 dB"),
            .init(position: 3, name: "Ratio", control: 0.2118, display: "2.1:1"),
            .init(position: 4, name: "Attack", control: 0.3, display: "15.0 ms"),
            .init(position: 5, name: "Release", control: 0.3361, display: "51.0 ms"),
            .init(position: 6, name: "Auto Rel", control: 1.0, display: "On"),
            .init(position: 7, name: "Make Up", control: 0.3636, display: "0.0 dB"),
            .init(position: 8, name: "AutoGain", control: 1.0, display: "-12dB"),
            .init(position: 9, name: "Knee", control: 0.7, display: "0.7"),
            .init(position: 10, name: "Peak/RMS", control: 1.0, display: "RMS"),
            .init(position: 11, name: "LimitrOn", control: 0.0, display: "Off"),
            .init(position: 12, name: "LimtThrs", control: 1.0, display: "0.0 dB"),
            .init(position: 13, name: "Distrton", control: 0.0, display: "Off"),
            .init(position: 14, name: "Mix", control: 1.0, display: "100.0 %"),
            .init(position: 15, name: "SiChDetc", control: 0.0, display: "Max"),
            .init(position: 16, name: "State", control: 0.0, display: "Off"),
            .init(position: 17, name: "Mode", control: 0.0, display: "LP"),
            .init(position: 18, name: "Freq", control: 0.8537, display: "7040.0Hz"),
            .init(position: 19, name: "Q", control: 0.3, display: "1.00"),
            .init(position: 20, name: "Gain", control: 0.5, display: "0.0 dB"),
        ],
        channelEQ: [
            .init(position: 1, name: "LoCutSlp", control: 0.2, display: "12dB/Oct"),
            .init(position: 2, name: "LoShGain", control: 0.5, display: "0.0 dB"),
            .init(position: 3, name: "Peak1Gai", control: 0.5, display: "0.0 dB"),
            .init(position: 4, name: "Peak2Gai", control: 0.5, display: "0.0 dB"),
            .init(position: 5, name: "Peak3Gai", control: 0.5, display: "0.0 dB"),
            .init(position: 6, name: "Peak4Gai", control: 0.5, display: "0.0 dB"),
            .init(position: 7, name: "HiShGain", control: 0.5, display: "0.0 dB"),
            .init(position: 8, name: "HiCutSlp", control: 0.6, display: "24dB/Oct"),
            .init(position: 9, name: "LoCutFrq", control: 0.0, display: "20.0 Hz"),
            .init(position: 10, name: "LoShFreq", control: 0.1905, display: "75.0 Hz"),
            .init(position: 11, name: "Peak1Frq", control: 0.2381, display: "100 Hz"),
            .init(position: 12, name: "Peak2Frq", control: 0.3571, display: "250 Hz"),
            .init(position: 13, name: "Peak3Frq", control: 0.5752, display: "1040 Hz"),
            .init(position: 14, name: "Peak4Frq", control: 0.6905, display: "2500 Hz"),
            .init(position: 15, name: "HiShFreq", control: 0.8571, display: "7500 Hz"),
            .init(position: 16, name: "HiCutFrq", control: 1.0, display: "20000 Hz"),
            .init(position: 17, name: "Lo Cut Q", control: 0.2835, display: "0.71"),
            .init(position: 18, name: "Lo Sh Q", control: 0.7692, display: "1.00"),
            .init(position: 19, name: "Peak 1 Q", control: 0.2598, display: "0.60"),
            .init(position: 20, name: "Peak 2 Q", control: 0.1575, display: "0.30"),
            .init(position: 21, name: "Peak 3 Q", control: 0.2047, display: "0.41"),
            .init(position: 22, name: "Peak 4 Q", control: 0.1024, display: "0.20"),
            .init(position: 23, name: "Hi Sh Q", control: 0.7692, display: "1.00"),
            .init(position: 24, name: "Hi Cut Q", control: 0.2835, display: "0.71"),
            .init(position: 25, name: "LoCuOn/O", control: 0.0, display: "Off"),
            .init(position: 26, name: "LoShOn/O", control: 1.0, display: "On"),
            .init(position: 27, name: "Pe1On/Of", control: 1.0, display: "On"),
            .init(position: 28, name: "Pe2On/Of", control: 1.0, display: "On"),
            .init(position: 29, name: "Pe3On/Of", control: 1.0, display: "On"),
            .init(position: 30, name: "Pe4On/Of", control: 1.0, display: "On"),
            .init(position: 31, name: "HiShOn/O", control: 1.0, display: "On"),
            .init(position: 32, name: "HiCuOn/O", control: 0.0, display: "Off"),
            .init(position: 33, name: "AnOn/Off", control: 1.0, display: "On"),
            .init(position: 34, name: "AnalzrMd", control: 0.0, display: "Peak"),
            .init(position: 35, name: "AnlzrDcy", control: 0.5, display: "10 dB/s"),
            .init(position: 36, name: "AnlzrPos", control: 1.0, display: "Post EQ"),
            .init(position: 37, name: "AnlzResl", control: 0.5, display: "Medum(40"),
            .init(position: 38, name: "AnlzrTop", control: 0.3333, display: "0 dB"),
            .init(position: 39, name: "Gai-QCou", control: 1.0, display: "On"),
            .init(position: 40, name: "Ga-QCoup", control: 0.0, display: "Prprtonl"),
            .init(position: 41, name: "MastGain", control: 0.5, display: "0.0 dB"),
        ],
    ]

    /// The first value, then runs of equal steps: (step, how many). `unread`: positions whose text was never read.
    private static func scale(_ first: Double, _ runs: [(Double, Int)], unread: [Int] = []) -> [Double] {
        var values = [first]
        for (step, count) in runs {
            let from = values[values.count - 1]
            for index in 1...count { values.append(((from + step * Double(index)) * 100_000).rounded() / 100_000) }
        }
        for position in unread { values[position] = .nan }
        return values
    }

    private static let mix: [Double] = scale(0, [
                (0.5, 200),
            ])
    private static let half: [Double] = scale(-24, [
                (0.5, 96),
            ])
    private static let eqHz: [Double] = scale(20, [
                (0.2, 150), (0.5, 100), (1, 100), (2, 150), (5, 100), (10, 100), (20, 150), (50, 100), (100, 100),
            ])
    private static let eqQ: [Double] = scale(0.1, [
                (0.005, 4), (0.01, 2), (0.005, 2), (0.01, 5), (0.015, 2), (0.01, 2), (0.015, 2), (0.02, 1), (0.01, 1),
                (0.02, 5), (0.025, 4), (0.03, 3), (0.04, 1), (0.035, 2), (0.04, 2), (0.045, 2), (0.05, 2), (0.06, 2),
                (0.067, 2), (0.066, 1), (0.05, 2), (0.1, 8), (0.15, 4), (0.133, 1), (0.134, 1), (0.133, 1), (0.2, 4),
                (0.25, 4), (0.3, 4), (0.4, 4), (0.433, 2), (0.434, 1), (0.45, 2), (0.5, 2), (1, 2), (0.5, 2),
                (1, 8), (1.333, 2), (1.334, 1), (1.5, 4), (2, 6), (2.5, 2), (3, 2), (3.333, 2), (3.334, 1),
                (3.5, 2), (4, 2), (5, 4),
            ], unread: [1, 3, 5, 7, 9, 10, 12, 14, 16, 18, 22, 24, 27, 29, 31, 35, 37, 39, 41, 43, 45, 46, 48, 50, 52, 54, 56, 58, 60, 62, 63, 65, 67, 69, 71, 73, 75, 77, 79, 81, 82, 84, 86, 88, 90, 92, 94, 96, 98, 100, 101, 103, 105, 107, 109, 111, 113, 115, 117, 118, 120, 122, 124, 126])
    private static let eqGain: [Double] = scale(-24, [
                (0.1, 480),
            ])
    private static let eqShelfQ: [Double] = scale(0.1, [
                (0.01, 1), (0, 1), (0.01, 2), (0, 1), (0.01, 8), (0.015, 2), (0.01, 1), (0.02, 1), (0.01, 1),
                (0.02, 7), (0.03, 1), (0.02, 1), (0.03, 3), (0.035, 2), (0.04, 3), (0.05, 1), (0.04, 1), (0.05, 1),
                (0.06, 1), (0.05, 1), (0.1, 1), (0, 1), (0.1, 2), (0, 1), (0.1, 7),
            ], unread: [7, 11, 14, 31, 48])

    private static let compressorParameters: [SurfaceParameter] = [
        .init(key: "circuit_type", surfaceName: "CirctTyp", unit: "string", scale: .choices([.init(text: "PltnDigt", name: "Platinum Digital"), .init(text: "Studio A", name: "Studio VCA"), .init(text: "Studio T", name: "Studio FET"), .init(text: "ClassicA", name: "Classic VCA"), .init(text: "VintageA", name: "Vintage VCA"), .init(text: "VintageT", name: "Vintage FET"), .init(text: "VintgOpt", name: "Vintage Opto")]), aliases: ["type", "circuit model"]),
        .init(key: "threshold", surfaceName: "Thrs", unit: "dB", scale: .numbers(scale(-50, [
                (0.5, 100),
            ]))),
        .init(key: "ratio", surfaceName: "Ratio", unit: ":1", scale: .numbers(scale(1, [
                (0, 1), (0.1, 1), (0.05, 6), (0, 1), (0.1, 2), (0.05, 2), (0.1, 1), (0, 1), (0.1, 3),
                (0, 1), (0.1, 8), (0.2, 1), (0.1, 2), (0.2, 1), (0.1, 2), (0.2, 2), (0.1, 1), (0.2, 8),
                (0.3, 1), (0.2, 1), (0.3, 1), (0.2, 1), (0.3, 5), (0.4, 1), (0.3, 1), (0.4, 2), (0.2, 1),
                (1, 1), (0.333, 2), (0.334, 1), (0.5, 4), (1, 1), (0, 1), (1, 1), (0, 1), (1, 3),
                (0, 1), (1, 11),
            ], unread: [3, 5, 7, 12, 60, 61, 63, 65]))),
        .init(key: "attack", surfaceName: "Attack", unit: "ms", scale: .numbers(scale(0, [
                (0.5, 40), (3, 60),
            ]))),
        .init(key: "release", surfaceName: "Release", unit: "ms", scale: .numbers(scale(5, [
                (0.3, 2), (0.4, 1), (0.3, 1), (0.4, 3), (0.5, 1), (0.4, 1), (0.5, 1), (0.6, 1), (0.5, 1),
                (1, 1), (0.5, 2), (1, 1), (0.5, 2), (1, 7), (2, 1), (1, 2), (2, 2), (1, 1),
                (2, 5), (3, 1), (2, 1), (3, 4), (4, 1), (3, 1), (4, 2), (5, 1), (4, 1),
                (5, 2), (6, 1), (3, 1), (10, 1), (0, 1), (10, 3), (5, 2), (10, 4), (20, 1),
                (10, 3), (20, 1), (10, 1), (20, 7), (30, 1), (20, 1), (30, 4), (40, 2), (30, 1),
                (50, 1), (40, 1), (50, 4), (20, 1), (100, 2), (0, 1), (100, 10), (200, 1), (100, 2),
                (200, 2), (100, 1), (200, 3), (300, 1), (200, 1), (300, 1), (200, 1), (300, 1),
            ], unread: [14, 17, 58]))),
        .init(key: "auto_release", surfaceName: "Auto Rel", unit: "boolean", scale: .onOff, aliases: ["Auto Release"]),
        .init(key: "makeup", surfaceName: "Make Up", unit: "dB", scale: .numbers(scale(-20, [
                (0.5, 80), (1, 30),
            ])), aliases: ["make-up", "makeup gain"]),
        .init(key: "auto_gain", surfaceName: "AutoGain", unit: "string", scale: .choices([.init(text: "Off", name: "Off"), .init(text: "0dB", name: "0 dB"), .init(text: "-12dB", name: "-12 dB")])),
        .init(key: "knee", surfaceName: "Knee", unit: "none", scale: .numbers(scale(0, [
                (0.1, 10),
            ]))),
        .init(key: "detection", surfaceName: "Peak/RMS", unit: "string", scale: .choices([.init(text: "Peak", name: "Peak"), .init(text: "RMS", name: "RMS")])),
        .init(key: "limiter_on", surfaceName: "LimitrOn", unit: "boolean", scale: .onOff, aliases: ["Limiter On"]),
        .init(key: "limiter_threshold", surfaceName: "LimtThrs", unit: "dB", scale: .numbers(scale(-10, [
                (0.1, 100),
            ]))),
        .init(key: "distortion", surfaceName: "Distrton", unit: "string", scale: .choices([.init(text: "Off", name: "Off"), .init(text: "Soft", name: "Soft"), .init(text: "Hard", name: "Hard"), .init(text: "Clip", name: "Clip")])),
        .init(key: "mix", surfaceName: "Mix", unit: "%", scale: .numbers(mix)),
        .init(key: "sidechain_detection", surfaceName: "SiChDetc", unit: "string", scale: .choices([.init(text: "Max", name: "Max"), .init(text: "Sum", name: "Sum")])),
        .init(key: "sidechain_filter", surfaceName: "State", unit: "string", scale: .choices([.init(text: "Off", name: "Off"), .init(text: "Listen", name: "Listen"), .init(text: "On", name: "On")])),
        .init(key: "sidechain_filter_mode", surfaceName: "Mode", unit: "string", scale: .choices([.init(text: "LP", name: "LP"), .init(text: "BP", name: "BP"), .init(text: "HP", name: "HP"), .init(text: "Par EQ", name: "Par EQ"), .init(text: "Hi Shelf", name: "Hi Shelf")])),
        .init(key: "sidechain_filter_frequency", surfaceName: "Freq", unit: "Hz", scale: .numbers(scale(16.352, [
                (0.972, 1), (1.03, 1), (1.092, 1), (1.156, 1), (1.225, 1), (1.298, 1), (1.375, 1), (1.457, 1), (1.544, 1),
                (1.635, 1), (1.732, 1), (1.836, 1), (1.945, 1), (2.06, 1), (2.183, 1), (2.312, 1), (2.45, 1), (2.596, 1),
                (2.75, 1), (2.914, 1), (3.087, 1), (3.271, 1), (3.465, 1), (3.671, 1), (3.889, 1), (4.121, 1), (4.365, 1),
                (4.625, 1), (4.901, 1), (5.191, 1), (5.501, 1), (5.829, 1), (6.17, 1), (6.54, 1), (6.93, 1), (7.34, 1),
                (7.78, 1), (8.24, 1), (8.74, 1), (9.25, 1), (9.8, 1), (10.38, 1), (11, 1), (11.66, 1), (12.34, 1),
                (13.08, 1), (13.86, 1), (14.69, 1), (15.56, 1), (16.48, 1), (17.46, 1), (18.5, 1), (19.6, 1), (20.77, 1),
                (22, 1), (23.31, 1), (24.69, 1), (26.17, 1), (27.72, 1), (29.37, 1), (31.11, 1), (32.96, 1), (34.93, 1),
                (37, 1), (39.2, 1), (41.53, 1), (44.01, 1), (46.62, 1), (49.39, 1), (52.32, 1), (55.44, 1), (58.73, 1),
                (62.2, 1), (66, 1), (69.8, 1), (74, 1), (78.4, 1), (83.1, 1), (88, 1), (93.2, 1), (98.8, 1),
                (104.7, 1), (110.8, 1), (117.5, 1), (124.5, 1), (131.8, 1), (139.7, 1), (148, 1), (156.8, 1), (166.2, 1),
                (176, 1), (186.4, 1), (197.6, 1), (209.3, 1), (221.8, 1), (234.9, 1), (248.9, 1), (263.7, 1), (279.4, 1),
                (296, 1), (313.6, 1), (332.3, 1), (352, 1), (373, 1), (395.1, 1), (418.6, 1), (443.5, 1), (469.9, 1),
                (497.8, 1), (527.4, 1), (558.8, 1), (592, 1), (627, 1), (665, 1), (704, 1), (746, 1), (790, 1),
                (837, 1), (887, 1), (940, 1), (996, 1), (1054, 1), (1118, 1),
            ]))),
        .init(key: "sidechain_filter_q", surfaceName: "Q", unit: "Q", scale: .numbers(scale(0.56, [
                (0, 1), (0.07, 1), (0.08, 2), (0.1, 1), (0.11, 1), (0.1, 1), (0.2, 1), (0.1, 1), (0.2, 4),
                (0.3, 2), (0.4, 1), (0.3, 1), (0.5, 3),
            ], unread: [0]))),
        .init(key: "sidechain_filter_gain", surfaceName: "Gain", unit: "dB", scale: .numbers(half)),
    ]

    private static let channelEQParameters: [SurfaceParameter] = [
        .init(key: "low_cut_on", surfaceName: "LoCuOn/O", unit: "boolean", scale: .onOff),
        .init(key: "low_cut_frequency", surfaceName: "LoCutFrq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "low_cut_q", surfaceName: "Lo Cut Q", unit: "Q", scale: .numbers(eqQ)),
        .init(key: "low_cut_slope", surfaceName: "LoCutSlp", unit: "string", scale: .choices([.init(text: "6 dB/Oct", name: "6 dB/Oct"), .init(text: "12dB/Oct", name: "12 dB/Oct"), .init(text: "18dB/Oct", name: "18 dB/Oct"), .init(text: "24dB/Oct", name: "24 dB/Oct"), .init(text: "36dB/Oct", name: "36 dB/Oct"), .init(text: "48dB/Oct", name: "48 dB/Oct")])),
        .init(key: "low_shelf_on", surfaceName: "LoShOn/O", unit: "boolean", scale: .onOff),
        .init(key: "low_shelf_frequency", surfaceName: "LoShFreq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "low_shelf_gain", surfaceName: "LoShGain", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "low_shelf_q", surfaceName: "Lo Sh Q", unit: "Q", scale: .numbers(eqShelfQ)),
        .init(key: "peak_1_on", surfaceName: "Pe1On/Of", unit: "boolean", scale: .onOff),
        .init(key: "peak_1_frequency", surfaceName: "Peak1Frq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "peak_1_gain", surfaceName: "Peak1Gai", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "peak_1_q", surfaceName: "Peak 1 Q", unit: "Q", scale: .numbers(eqQ)),
        .init(key: "peak_2_on", surfaceName: "Pe2On/Of", unit: "boolean", scale: .onOff),
        .init(key: "peak_2_frequency", surfaceName: "Peak2Frq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "peak_2_gain", surfaceName: "Peak2Gai", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "peak_2_q", surfaceName: "Peak 2 Q", unit: "Q", scale: .numbers(eqQ)),
        .init(key: "peak_3_on", surfaceName: "Pe3On/Of", unit: "boolean", scale: .onOff),
        .init(key: "peak_3_frequency", surfaceName: "Peak3Frq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "peak_3_gain", surfaceName: "Peak3Gai", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "peak_3_q", surfaceName: "Peak 3 Q", unit: "Q", scale: .numbers(eqQ)),
        .init(key: "peak_4_on", surfaceName: "Pe4On/Of", unit: "boolean", scale: .onOff),
        .init(key: "peak_4_frequency", surfaceName: "Peak4Frq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "peak_4_gain", surfaceName: "Peak4Gai", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "peak_4_q", surfaceName: "Peak 4 Q", unit: "Q", scale: .numbers(eqQ)),
        .init(key: "high_shelf_on", surfaceName: "HiShOn/O", unit: "boolean", scale: .onOff),
        .init(key: "high_shelf_frequency", surfaceName: "HiShFreq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "high_shelf_gain", surfaceName: "HiShGain", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "high_shelf_q", surfaceName: "Hi Sh Q", unit: "Q", scale: .numbers(eqShelfQ)),
        .init(key: "high_cut_on", surfaceName: "HiCuOn/O", unit: "boolean", scale: .onOff),
        .init(key: "high_cut_frequency", surfaceName: "HiCutFrq", unit: "Hz", scale: .numbers(eqHz)),
        .init(key: "high_cut_q", surfaceName: "Hi Cut Q", unit: "Q", scale: .numbers(eqQ)),
        .init(key: "high_cut_slope", surfaceName: "HiCutSlp", unit: "string", scale: .choices([.init(text: "6 dB/Oct", name: "6 dB/Oct"), .init(text: "12dB/Oct", name: "12 dB/Oct"), .init(text: "18dB/Oct", name: "18 dB/Oct"), .init(text: "24dB/Oct", name: "24 dB/Oct"), .init(text: "36dB/Oct", name: "36 dB/Oct"), .init(text: "48dB/Oct", name: "48 dB/Oct")])),
        .init(key: "master_gain", surfaceName: "MastGain", unit: "dB", scale: .numbers(eqGain)),
        .init(key: "gain_q_couple", surfaceName: "Gai-QCou", unit: "boolean", scale: .onOff),
        .init(key: "gain_q_couple_strength", surfaceName: "Ga-QCoup", unit: "string", scale: .choices([.init(text: "Prprtonl", name: "Proportional"), .init(text: "Light", name: "Light"), .init(text: "Medium", name: "Medium"), .init(text: "Strong", name: "Strong"), .init(text: "AsmmLigh", name: "Asymmetric Light"), .init(text: "AsmmMedu", name: "Asymmetric Medium"), .init(text: "AsmmStrn", name: "Asymmetric Strong")])),
    ]
}
