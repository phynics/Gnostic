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

    @Test("A resolved permission cannot carry action detail from the wire")
    func permissionStatusDecode() throws {
        let raw = #"{"correlationID":"c","toolCallID":"t","title":"run","status":"approved","detail":{"kind":"command","text":"secret","truncated":false}}"#
        let state = try JSONDecoder().decode(TurnPermissionState.self, from: Data(raw.utf8))
        #expect(state.detail == nil)
        #expect(!String(decoding: try JSONEncoder().encode(state), as: UTF8.self).contains("secret"))
    }

    @Test("An escaped title leaves room for the pending permission envelope", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func permissionEnvelope(profile: WireProfile) async throws {
        let store = AscendantTurnUpdateStore()
        let timeline = UUID(), turn = String(repeating: "\u{1}", count: 128)
        let state = TurnPermissionState(
            correlationID: UUID().uuidString, toolCallID: turn,
            title: String(repeating: "\u{1}", count: 256), status: "pending",
            detail: .init(kind: .command, text: String(repeating: "a", count: 65_536))
        )
        let update = try await store.append(
            timelineID: timeline, clientTurnID: turn, kind: "permission_state", permissionState: state
        )
        #expect(update.permissionState?.correlationID == state.correlationID)
        #expect(update.permissionState?.toolCallID == "sha256:" + SHA256.hexDigest(turn))
        #expect(update.permissionState?.titleTruncated == true)
        #expect(update.permissionState?.detail == state.detail)
        let event = AscendantTurnUpdateStore.Event(timelineID: timeline, clientTurnID: turn, update: update)
        let envelope = ["privateData": try JSONSerialization.jsonObject(with: JSONEncoder().encode(event))]
        let codec = AxolotyPayloadCodec(profile: profile)
        _ = try codec.encodeChannel(envelope, channelID: AscendantTurnProvider.updateChannel)
    }

    @Test("Long tool IDs stay distinct across permission, tool updates and replay")
    func toolDisplayIdentity() async throws {
        let store = AscendantTurnUpdateStore(), timeline = UUID()
        let prefix = String(repeating: "a", count: 128)
        var ids: [String] = []
        let escaped = String(repeating: "\n", count: 64)
        for id in [prefix, prefix + "1", prefix + "2", escaped, escaped + "a"] {
            let tool = try await store.append(
                timelineID: timeline, clientTurnID: "turn", kind: "tool_state",
                toolState: .init(toolCallID: id, status: "pending")
            )
            let update = try await store.append(
                timelineID: timeline, clientTurnID: "turn", kind: "permission_state",
                permissionState: .init(correlationID: UUID().uuidString, toolCallID: id, title: "Run", status: "pending")
            )
            let display = try #require(update.permissionState?.toolCallID)
            #expect(tool.toolState?.toolCallID == display)
            ids.append(display)
        }
        #expect(ids.first == prefix)
        #expect(ids[3] == escaped)
        #expect(ids[4] == "sha256:" + SHA256.hexDigest(escaped + "a"))
        #expect(Set(ids).count == 5)
        let replay = try await store.replay(timelineID: timeline, clientTurnID: "turn")
        #expect(replay.updates.compactMap { $0.permissionState?.toolCallID } == ids)
    }

    @Test("Only a pending permission gets extra channel capacity", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func permissionChannelBudget(profile: WireProfile) throws {
        let codec = AxolotyPayloadCodec(profile: profile)
        let channel = AscendantTurnProvider.updateChannel
        let command = String(repeating: "\u{1}", count: 65_536)
        let state = TurnPermissionState(
            correlationID: "permission", toolCallID: "tool", title: "Run", status: "pending",
            detail: .init(kind: .command, text: command, cwd: "/here")
        )
        let update = TurnUpdate(sequence: 1, kind: .permissionState, permissionState: state)
        let event = AscendantTurnUpdateStore.Event(timelineID: UUID(), clientTurnID: "test", update: update)
        _ = try AscendantTurnProvider.updateEvent(event)
        let envelope = ["privateData": try JSONSerialization.jsonObject(with: JSONEncoder().encode(event))]
        let payload = try codec.encodeChannel(envelope, channelID: channel)
        let decoded = try codec.channelObject(payload, channelID: channel)
        let data = try JSONSerialization.data(withJSONObject: #require(decoded["privateData"]))
        #expect(try JSONDecoder().decode(AscendantTurnUpdateStore.Event.self, from: data) == event)
        #expect(throws: (any Error).self) { try codec.encodeChannel(envelope, channelID: "other") }
        #expect(throws: (any Error).self) { try codec.channelObject(payload, channelID: "other") }
        var padded = envelope
        padded["unrelated"] = String(repeating: "x", count: 2_048)
        #expect(throws: (any Error).self) { try codec.encodeChannel(padded, channelID: channel) }
        let invalid = try codec.encode(padded, family: .channel, maximumBytes: GnosticWirePayload.maximumBytes)
        #expect(throws: (any Error).self) { try codec.channelObject(invalid, channelID: channel) }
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
