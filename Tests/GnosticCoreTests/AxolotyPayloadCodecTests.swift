// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

struct AxolotyPayloadCodecTests {
    private let codec = AxolotyPayloadCodec(profile: .axoloty1CBOR)
    private let id = "b21d0000-0000-4000-8000-000000000002"

    @Test func objectTagsAndApplicationValuesRoundTrip() throws {
        let json = Data("""
        {"object":{"objectId":"\(id)","parentObjectId":"\(id)","locationId":"\(id)","objectType":"gnostic.test","name":"東京","app":{"objectId":"opaque","number":3.125,"unsigned":18446744073709551615,"flag":true,"array":[null,""]}}}
        """.utf8)
        let payload = try codec.encode(json, family: .advertise)
        try payload.withUnsafeBufferPointer { bytes in
            let reader = WireCodec(profile: .axoloty1CBOR).reader(
                bytes: try #require(bytes.baseAddress), length: bytes.count
            )
            let event = try AdvertiseWireData(from: reader)
            let expectedID = UUID16(bytes: try #require(UUID(uuidString: id)).uuid)
            let object = event.object.ownedBytes()
            try object.withUnsafeBufferPointer { objectBytes in
                let objectReader = WireCodec(profile: .axoloty1CBOR).reader(
                    bytes: try #require(objectBytes.baseAddress), length: objectBytes.count
                )
                #expect(objectReader.readUUID("objectId") == expectedID)
                #expect(objectReader.readUUID("parentObjectId") == expectedID)
                #expect(objectReader.readUUID("locationId") == expectedID)
            }
        }
        let decoded = try codec.json(payload, family: .advertise)
        let decoder = JSONDecoder()
        #expect(try decoder.decode(GnosticJSONValue.self, from: decoded) ==
            decoder.decode(GnosticJSONValue.self, from: json))
    }

    @Test func discoveryKeepsTextUUID() throws {
        let payload = try codec.encode(["objectId": id], family: .discover)
        try payload.withUnsafeBufferPointer { bytes in
            let reader = WireCodec(profile: .axoloty1CBOR).reader(
                bytes: try #require(bytes.baseAddress), length: bytes.count
            )
            #expect(reader.readString("objectId")?.ownedBytes() == Array(id.utf8))
        }
    }

    @Test func rejectsOversizeAndTrailingBytes() throws {
        let oversize = Data("{\"result\":\"\(String(repeating: "a", count: 2_048))\"}".utf8)
        #expect(throws: (any Error).self) { try codec.encode(oversize, family: .returnEvent) }
        let payload = try codec.encode(["result": "ok"], family: .returnEvent)
        #expect(throws: AxolotyPayloadCodec.InvalidPayload.self) {
            try codec.json(payload + [0xf6], family: .returnEvent)
        }
    }
}
