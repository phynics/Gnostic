// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
import GnosticProtocol

/// Encodes the compatibility layer's owned event values for the binding's
/// profile. Only UUID slots in the Axoloty event schema get CBOR tag 37.
struct AxolotyPayloadCodec: Sendable {
    let profile: WireProfile

    enum InvalidPayload: Error {
        case malformed
    }

    func encodeReturn(result: String, executionInfo: String? = nil) throws -> [UInt8] {
        var envelope = ["result": try JSONSerialization.jsonObject(with: Data(result.utf8))]
        if let executionInfo {
            envelope["executionInfo"] = try JSONSerialization.jsonObject(with: Data(executionInfo.utf8))
        }
        return try encode(envelope, family: .returnEvent)
    }

    func encode(_ envelope: [String: Any], family: RuntimeEventFamily) throws -> [UInt8] {
        let json = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        try GnosticWirePayload.validateEvent(json, context: "Axoloty event payload")
        return try encode(json, family: family)
    }

    func encode(_ json: Data, family: RuntimeEventFamily) throws -> [UInt8] {
        guard profile == .axoloty1CBOR else { return Array(json) }
        try GnosticWirePayload.validateEvent(json, context: "Axoloty event payload")
        let envelope = try JSONDecoder().decode([String: GnosticJSONValue].self, from: json)
        var buffer = [UInt8](repeating: 0, count: GnosticWirePayload.maximumBytes)
        let size = try buffer.withUnsafeMutableBufferPointer { storage in
            var writer = CBORWriter(buffer: storage.baseAddress!, capacity: storage.count)
            try Self.write(.dictionary(envelope), slot: .event(family), to: &writer, depth: 0)
            return writer.position
        }
        return Array(buffer.prefix(size))
    }

    func json(_ payload: [UInt8], family: RuntimeEventFamily) throws -> Data {
        guard profile == .axoloty1CBOR else { return Data(payload) }
        try GnosticWirePayload.validateEvent(Data(payload), context: "Axoloty event payload")
        let envelope = try payload.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { throw InvalidPayload.malformed }
            var validator = CBORReader(bytes: base, length: bytes.count)
            try validator.skipItem()
            guard validator.isAtEnd else { throw InvalidPayload.malformed }
            var reader = CBORReader(bytes: base, length: bytes.count)
            let value = try Self.read(bytes, from: &reader, slot: .event(family))
            guard case .dictionary = value else { throw InvalidPayload.malformed }
            return value
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    func object(_ payload: [UInt8], family: RuntimeEventFamily) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: json(payload, family: family)) as? [String: Any] else {
            throw InvalidPayload.malformed
        }
        return object
    }

    func advertisedObject(in envelope: [UInt8]) -> [UInt8]? {
        envelope.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return nil }
            let reader = WireCodec(profile: profile).reader(bytes: base, length: bytes.count)
            guard let event = try? AdvertiseWireData(from: reader) else { return nil }
            return event.object.ownedBytes()
        }
    }

    private enum Slot: Equatable {
        case event(RuntimeEventFamily), object, objects, uuid, uuids, value

        func field(_ key: String) -> Self {
            switch (self, key) {
            case (.object, "objectId"), (.object, "parentObjectId"), (.object, "locationId"): .uuid
            case (.event(.advertise), "object"), (.event(.resolve), "object"),
                 (.event(.update), "object"), (.event(.complete), "object"),
                 (.event(.channel), "object"): .object
            case (.event(.resolve), "relatedObjects"), (.event(.channel), "objects"),
                 (.event(.retrieve), "objects"), (.event(.retrieve), "object"): .objects
            case (.event(.deadvertise), "objectIds"): .uuids
            default: .value
            }
        }

        var element: Self {
            switch self {
            case .objects: .object
            case .uuids: .uuid
            default: .value
            }
        }
    }

    private static func write(
        _ value: GnosticJSONValue, slot: Slot, to writer: inout CBORWriter, depth: Int
    ) throws {
        guard depth <= WireBufferConfig.maxCBORNestingDepth else { throw InvalidPayload.malformed }
        switch value {
        case let .string(text) where slot == .uuid:
            guard let id = UUID(uuidString: text) else { throw InvalidPayload.malformed }
            try writer.writeUUID(UUID16(bytes: id.uuid))
        case let .string(text): try writeText(text, to: &writer)
        case let .integer(number): try writer.writeInteger(number)
        case let .unsignedInteger(number): try writer.writeUnsigned(number)
        case let .number(number): try writer.writeFloat64(number)
        case let .boolean(flag): try writer.writeBool(flag)
        case .null: try writer.writeNull()
        case let .array(elements):
            try writer.writeArrayHeader(elements.count)
            for element in elements {
                try write(element, slot: slot.element, to: &writer, depth: depth + 1)
            }
        case let .dictionary(fields):
            let keys = fields.keys.sorted {
                let left = $0.utf8, right = $1.utf8
                return left.count == right.count ? left.lexicographicallyPrecedes(right) : left.count < right.count
            }
            try writer.writeMapHeader(keys.count)
            for key in keys {
                try writeText(key, to: &writer)
                try write(fields[key]!, slot: slot.field(key), to: &writer, depth: depth + 1)
            }
        }
    }

    private static func writeText(_ text: String, to writer: inout CBORWriter) throws {
        let bytes = Array(text.utf8)
        try bytes.withUnsafeBufferPointer { buffer in
            let slice: ByteSlice
            if let base = buffer.baseAddress {
                slice = ByteSlice(bytes: base, length: buffer.count)
            } else {
                slice = .empty
            }
            try writer.writeTextString(slice)
        }
    }

    private static func read(
        _ bytes: UnsafeBufferPointer<UInt8>, from reader: inout CBORReader, slot: Slot
    ) throws -> GnosticJSONValue {
        guard !reader.isAtEnd else { throw InvalidPayload.malformed }
        let byte = bytes[bytes.count - reader.remaining]
        switch byte >> 5 {
        case 0:
            let value = try reader.readUnsigned()
            return Int64(exactly: value).map(GnosticJSONValue.integer) ?? .unsignedInteger(value)
        case 1: return .integer(try reader.readNegative())
        case 3: return .string(String(decoding: try reader.readTextString().ownedBytes(), as: UTF8.self))
        case 4:
            let count = try reader.readArrayHeader()
            return .array(try (0..<count).map { _ in try read(bytes, from: &reader, slot: slot.element) })
        case 5:
            let count = try reader.readMapHeader()
            var fields: [String: GnosticJSONValue] = [:]
            for _ in 0..<count {
                let key = String(decoding: try reader.readTextString().ownedBytes(), as: UTF8.self)
                fields[key] = try read(bytes, from: &reader, slot: slot.field(key))
            }
            return .dictionary(fields)
        case 6 where slot == .uuid:
            return .string(UUID(uuid: try reader.readUUID().bytes).uuidString.lowercased())
        case 7:
            switch byte {
            case 0xf4, 0xf5: return .boolean(try reader.readBool())
            case 0xf6:
                try reader.readNull()
                return .null
            default: return .number(try reader.readFloat())
            }
        default: throw InvalidPayload.malformed
        }
    }
}
