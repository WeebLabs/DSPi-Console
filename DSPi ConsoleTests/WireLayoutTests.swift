import XCTest
@testable import DSPi_Console

/// Every section of the parameter block (firmware bulk_params.h, V42) in one
/// place: each must start where the one before it ends.
final class WireLayoutTests: XCTestCase {

    func testSectionsFollowEachOther() {
        XCTAssertEqual(WIRE_FORMAT_VERSION, 42)
        let sections: [(String, Int, Int)] = [
            ("bypass", BULK_BYPASS_OFFSET, 4),
            ("loudness", BULK_LOUDNESS_OFFSET, 12),
            ("crossfeed", BULK_CROSSFEED_OFFSET, 16),
            ("crosspoints", BULK_CROSSPOINT_OFFSET, MAX_MATRIX_INPUTS * WIRE_MAX_OUTPUT_CHANNELS * WIRE_CROSSPOINT_SIZE),
            ("outputs", BULK_OUTPUTS_OFFSET, WIRE_MAX_OUTPUT_CHANNELS * 12),
            ("delays", BULK_DELAYS_OFFSET, WIRE_MAX_CHANNELS * 4),
            ("preamp", BULK_PREAMP_OFFSET, MAX_MATRIX_INPUTS * 4),
            ("eq", BULK_EQ_OFFSET, WIRE_MAX_CHANNELS * 12 * WIRE_BAND_PARAMS_SIZE),
            ("crossovers", BULK_CROSSOVER_OFFSET, WIRE_MAX_OUTPUT_CHANNELS * WIRE_MAX_XOVER_BANDS * WIRE_BAND_PARAMS_SIZE),
            ("names", BULK_CHANNEL_NAMES_OFFSET, WIRE_MAX_CHANNELS * 32),
            ("leveller", BULK_LEVELLER_OFFSET, 20),
            ("psybass", BULK_PSYBASS_OFFSET, 24),
            ("subharm", BULK_SUBHARM_OFFSET, WIRE_SUBHARM_PARAMS_SIZE),
            ("tube", BULK_TUBE_OFFSET, WIRE_TUBE_PARAMS_SIZE),
            ("spatial", BULK_SPATIAL_OFFSET, SPATIAL_CONFIG_SIZE),
            ("upmix", BULK_UPMIX_OFFSET, UPMIX_NUM_PROFILES * WIRE_UPMIX_PROFILE_SIZE),
            ("links", BULK_LINKS_OFFSET, ChannelLinkTable.count * ChannelLink.size),
            ("tone", BULK_TONE_OFFSET, WIRE_TONE_PARAMS_SIZE),
            ("recall", BULK_PRESET_RECALL_OFFSET, 4),
            ("wiring", BULK_WIRING_OFFSET, WIRING_RECORD_SIZE),
            ("input", BULK_INPUT_SOURCE_OFFSET, 4),
            ("master volume", BULK_MASTER_VOLUME_OFFSET, 16),
            ("user volume", BULK_USER_VOLUME_OFFSET, 16),
            ("LG", BULK_LG_OFFSET, 16),
            ("DAC mute", BULK_DAC_HW_MUTE_OFFSET, 16),
            ("limiter", BULK_LIMITER_OFFSET, WIRE_LIMITER_PARAMS_SIZE),
            ("decode", BULK_DECODE_OFFSET, WIRE_DECODE_PARAMS_SIZE),
        ]
        var end = 16   // the header
        for (name, offset, size) in sections {
            XCTAssertEqual(offset, end, name)
            end = offset + size
        }
        XCTAssertEqual(end, Int(BULK_PARAMS_SIZE))
        XCTAssertEqual(BULK_PARAMS_SIZE, 5692)
        XCTAssertEqual(UPMIX_CONFIG_PACKET_SIZE + UPMIX_CONFIG_EXT_SIZE, WIRE_UPMIX_PROFILE_SIZE)
    }

    /// The wiring record is packed, byte by byte as the device stores it.
    func testWiringRecordFields() {
        let fields: [(Int, Int)] = [
            (BULK_OUTPUT_PINS_OFFSET, 8), (BULK_OUTPUT_TYPES_OFFSET, 4), (BULK_I2S_BCK_PIN_OFFSET, 1),
            (BULK_MCK_PIN_OFFSET, 1), (BULK_MCK_ENABLED_OFFSET, 1), (BULK_MCK_MULTIPLIER_OFFSET, 1),
            (BULK_SPDIF_RX_PIN_OFFSET, 1), (BULK_I2S_RX_PIN_OFFSET, 1), (BULK_I2S_INPUT_RATE_P1_OFFSET, 1),
            (BULK_I2S_INPUT_CHANNELS_OFFSET, 1), (BULK_I2S_RX_PIN_EXT_OFFSET, 3), (BULK_ADAT_ENABLED_OFFSET, 1),
            (BULK_ADAT_PIN_OFFSET, 1), (BULK_INPUT_BLOCKS_OFFSET, 1), (BULK_SPDIF_RX_PIN_EXT_OFFSET, 2),
            (BULK_I2S_CLOCK_MODE_OFFSET, 1), (BULK_I2S_CLOCK_PIN_MODE_OFFSET, 1), (BULK_I2S_BCK_PIN_SLAVE_OFFSET, 1),
            (BULK_ADAT_INPUT_PIN_OFFSET, 1), (BULK_ADAT_INPUT_ENABLED_OFFSET, 1), (BULK_ADAT_INPUT_CLOCK_MODE_OFFSET, 1),
            (BULK_SPDIF_RX_PIN4_OFFSET, 1), (BULK_OUTPUT_PINS_R_OFFSET, 4), (BULK_PWM_LEVELS_OFFSET, 4),
            (BULK_OUTPUT_BLOCK_OFFSET, 1),
        ]
        var end = BULK_WIRING_OFFSET
        for (offset, size) in fields {
            XCTAssertEqual(offset, end)
            end = offset + size
        }
        XCTAssertEqual(end - BULK_WIRING_OFFSET, WIRING_RECORD_SIZE)
    }

    func testInputBlocksByte() {
        let b = InputBlocks(0x02 | 0x08)
        XCTAssertEqual([b.spdifCount], [3])
        XCTAssertFalse(b.spdifOn)
        XCTAssertTrue(b.i2sOn)
    }

    /// Where a change belongs, for "An automation changed ...".
    func testEveryOffsetOfTheSoundHasAGroup() {
        XCTAssertEqual(UnsavedChanges.group(ofOffset: BULK_BYPASS_OFFSET), "EQ bypass")
        XCTAssertEqual(UnsavedChanges.group(ofOffset: BULK_CROSSPOINT_OFFSET + 9), "the mixer")
        XCTAssertEqual(UnsavedChanges.group(ofOffset: BULK_EQ_OFFSET + 100), "filters")
        XCTAssertEqual(UnsavedChanges.group(ofOffset: BULK_PRESET_RECALL_OFFSET - 1), "tone")
        XCTAssertNil(UnsavedChanges.group(ofOffset: 0))
        XCTAssertNil(UnsavedChanges.group(ofOffset: BULK_LIMITER_OFFSET), "a device setting")
    }
}
