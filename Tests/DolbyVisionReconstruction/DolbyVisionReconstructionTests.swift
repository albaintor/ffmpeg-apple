import Foundation
import XCTest
import Libavutil
@testable import PrismCore

final class DolbyVisionReconstructionTests: XCTestCase {
    func testStrictELPixelFormatDoesNotFallBackToCPU() {
        let formats = [AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_NONE]
        formats.withUnsafeBufferPointer {
            XCTAssertEqual(SoftwareVideoDecoder.selectPixelFormat($0.baseAddress!,
                hardwareFormat: AV_PIX_FMT_VIDEOTOOLBOX, requireHardware: true), AV_PIX_FMT_NONE)
            XCTAssertEqual(SoftwareVideoDecoder.selectPixelFormat($0.baseAddress!,
                hardwareFormat: AV_PIX_FMT_VIDEOTOOLBOX, requireHardware: false), AV_PIX_FMT_YUV420P10LE)
        }
        let hardware = [AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_VIDEOTOOLBOX, AV_PIX_FMT_NONE]
        hardware.withUnsafeBufferPointer {
            XCTAssertEqual(SoftwareVideoDecoder.selectPixelFormat($0.baseAddress!,
                hardwareFormat: AV_PIX_FMT_VIDEOTOOLBOX, requireHardware: true), AV_PIX_FMT_VIDEOTOOLBOX)
        }
    }

    func testExtractsInnerHEVCNALsAndDropsBaseAndRPU() {
        let bytes: [UInt8] = [
            0,0,0,3, 0x02,0x01,0xaa, // BL
            0,0,0,3, 0x7c,0x01,0xbb, // RPU
            0,0,0,5, 0x7e,0x01,0x40,0x01,0xcc, // wrapped VPS
            0,0,0,5, 0x7e,0x01,0x02,0x01,0xdd // wrapped picture
        ]
        XCTAssertEqual(bytes.withUnsafeBufferPointer {
            DolbyVisionReconstruction.enhancementAnnexB($0, lengthSize: 4)
        }, Data([0,0,0,1,0x40,0x01,0xcc,0,0,0,1,0x02,0x01,0xdd]))
    }

    func testRejectsTruncationAndEmptyInnerNAL() {
        for bytes: [UInt8] in [[0,0,0,6,0x7e,0x01,0x40], [0,0,0,3,0x7e,0x01,0x40]] {
            XCTAssertNil(bytes.withUnsafeBufferPointer {
                DolbyVisionReconstruction.enhancementAnnexB($0, lengthSize: 4)
            })
        }
    }

    func testNoEnhancementLayerReturnsEmptyData() {
        let bytes: [UInt8] = [0,0,0,3,0x02,0x01,0xaa]
        XCTAssertEqual(bytes.withUnsafeBufferPointer {
            DolbyVisionReconstruction.enhancementAnnexB($0, lengthSize: 4)
        }, Data())
    }
}
