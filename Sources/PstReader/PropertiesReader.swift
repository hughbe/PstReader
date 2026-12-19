//
//  PropertiesReader.swift
//
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import Foundation
import MAPI

/// Where an object's stored properties come from: a property context, a table row, or a dictionary of factories.
/// A value is decoded only when it's read.
internal protocol PropertySource: AnyObject, Sendable {
    /// The IDs of the stored properties, in ascending order.
    var ids: [UInt16] { get }
    func contains(id: UInt16) -> Bool
    /// The value of a stored property, or nil if the property isn't stored.
    func value(id: UInt16) throws -> Any?
    /// Where a stored property's value is in the file, or nil if the property isn't stored there.
    func location(id: UInt16) throws -> ValueLocation?
    /// The type a stored property's record gives it, or nil if it isn't stored or the source has no types.
    func storedType(id: UInt16) -> UInt16?
    /// A stored property's type and bytes, or nil if it isn't stored or the source doesn't read from the file.
    func storedValue(id: UInt16) throws -> StoredValue?
    /// The code page the source decodes PtypString8 values with, or nil for the default.
    var codePage: UInt32? { get }
}

extension PropertySource {
    func location(id: UInt16) throws -> ValueLocation? {
        return nil
    }

    func storedType(id: UInt16) -> UInt16? {
        return nil
    }

    func storedValue(id: UInt16) throws -> StoredValue? {
        return nil
    }

    var codePage: UInt32? {
        return nil
    }
}

/// Stored properties given as one factory each.
private final class FactorySource: PropertySource {
    let factories: [UInt16: @Sendable () throws -> Any?]
    let ids: [UInt16]

    init(_ factories: [UInt16: @Sendable () throws -> Any?]) {
        self.factories = factories
        self.ids = factories.keys.sorted()
    }

    func contains(id: UInt16) -> Bool {
        return factories[id] != nil
    }

    func value(id: UInt16) throws -> Any? {
        return try factories[id]?()
    }
}

/// An object's properties. Each value is decoded the first time it's read, and kept. A reader can be used from
/// several threads at once.
/// Safe to share between threads: its sources and factories are `Sendable`, and `cachedProperties` is only read
/// and written while holding `lock`. The values it returns are those SwiftMAPI parses, which are `Sendable`, and
/// Foundation and standard library values.
public final class PropertiesReader: @unchecked Sendable {
    /// A reader whose values come from these closures, keyed by property ID. Each is called the first time its
    /// value is read.
    public convenience init(propertyFactories: [UInt16: @Sendable () throws -> Any?]) {
        self.init(source: FactorySource(propertyFactories))
    }

    internal init(source: PropertySource, overrides: [UInt16: @Sendable () throws -> Any?] = [:], unlisted: [UInt16: @Sendable () throws -> Any?] = [:]) {
        self.source = source
        self.overrides = overrides
        self.unlistedFactories = unlisted
    }

    private let source: PropertySource
    /// [MS-PST] 2.5.3: calculated properties that are listed. One with the ID of a stored property replaces it.
    private let overrides: [UInt16: @Sendable () throws -> Any?]
    /// [MS-PST] 2.5.3.4: calculated properties whose List behavior is NEVER, and stored properties
    /// that aren't listed. They can be read with getProperty, but getAllProperties and descriptions
    /// leave them out.
    private let unlistedFactories: [UInt16: @Sendable () throws -> Any?]
    private let lock = Lock()
    private var cachedProperties: [UInt16: Any?] = [:]

    /// The IDs of every property `getAllProperties` returns, in ascending order, without reading any of them.
    public var propertyIds: [UInt16] {
        if overrides.isEmpty && unlistedFactories.isEmpty {
            return source.ids
        }

        return source.ids.filter { overrides[$0] == nil && unlistedFactories[$0] == nil }.merged(with: overrides.keys.sorted())
    }

    /// Calls `body` with each listed property and what reads it.
    private func forEachListed(_ body: (UInt16, @Sendable () throws -> Any?) -> Void) {
        let source = self.source
        for id in source.ids where overrides[id] == nil && unlistedFactories[id] == nil {
            body(id) { try source.value(id: id) }
        }
        for (id, factory) in overrides {
            body(id, factory)
        }
    }

    /// Every property that can be read. As with MAPI's GetProps, a value that can't be read, for example
    /// because the block holding it is damaged, is left out and the rest are still returned:
    /// `getAllProperties(unreadable:)` says which were left out and why.
    public func getAllProperties() throws -> [UInt16: Any?] {
        var unreadable: [UInt16: Error] = [:]
        return getAllProperties(unreadable: &unreadable)
    }

    /// Every property that can be read. Each one that can't is left out and added to `unreadable`, with the
    /// error reading it gave.
    public func getAllProperties(unreadable: inout [UInt16: Error]) -> [UInt16: Any?] {
        var properties: [UInt16: Any] = [:]
        properties.reserveCapacity(source.ids.count + overrides.count)

        forEachListed { id, read in
            do {
                properties[id] = try read()
            } catch {
                unreadable[id] = error
            }
        }

        return properties
    }

    /// Every property, for describing: one that throws is replaced by a string naming the error
    /// rather than failing the whole read.
    internal func describableProperties() -> [UInt16: Any?] {
        var properties: [UInt16: Any] = [:]
        properties.reserveCapacity(source.ids.count + overrides.count)

        forEachListed { id, read in
            do {
                properties[id] = try read()
            } catch {
                properties[id] = "<unreadable: \(error)>"
            }
        }

        return properties
    }

    /// Whether the property is present, without reading it.
    public func hasProperty(id: UInt16) -> Bool {
        return overrides[id] != nil || source.contains(id: id) || unlistedFactories[id] != nil
    }

    /// The type a stored property is stored with, without reading its value: nil if the property isn't stored,
    /// or if its source, such as a table row, doesn't record one for each property.
    internal func storedType(id: UInt16) -> UInt16? {
        return source.storedType(id: id)
    }

    /// The property's type and bytes as the file stores them, before they're decoded: nil if the object doesn't
    /// store the property, or its properties weren't read from the file.
    ///
    /// This is the stored value even where `getProperty` returns one PstReader calculates ([MS-PST] 2.5.3).
    /// `isCalculated(id:)` says which. Throws if the value can't be read.
    public func storedValue(id: UInt16) throws -> StoredValue? {
        return try source.storedValue(id: id)
    }

    /// The code page the object's PtypString8 values are decoded with: the one in the object's own PidTagMessageCodepage,
    /// or else Windows-1252 (1252). A `StoredValue` of a PtypString8 value is in this code page.
    public var string8CodePage: UInt32 {
        return source.codePage ?? String8.defaultCodePage
    }

    /// Returns a reader with these properties plus `overrides`, which replace any property with the
    /// same ID, and `unlisted`, which can be read but aren't listed. The stored properties are shared, not copied.
    internal func adding(_ overrides: [UInt16: @Sendable () throws -> Any?], unlisted: [UInt16: @Sendable () throws -> Any?] = [:]) -> PropertiesReader {
        return PropertiesReader(source: source,
                                overrides: self.overrides.merging(overrides) { $1 },
                                unlisted: unlistedFactories.merging(unlisted) { $1 })
    }

    /// Whether the property's value is the stored one, rather than calculated or missing.
    internal func isStored(id: UInt16) -> Bool {
        return overrides[id] == nil && unlistedFactories[id] == nil && source.contains(id: id)
    }

    /// What reads the property, if it's present.
    internal func factory(id: UInt16) -> (@Sendable () throws -> Any?)? {
        if let factory = overrides[id] ?? unlistedFactories[id] {
            return factory
        }
        if source.contains(id: id) {
            let source = self.source
            return { try source.value(id: id) }
        }

        return nil
    }

    /// Where a property's stored value is in the file: the blocks and bytes it's read from, and the PC record or
    /// table cell that holds or names it. Nil if the object doesn't store the property, or its properties weren't
    /// read from the file.
    ///
    /// This is the stored value even where `getProperty` returns one PstReader calculates ([MS-PST] 2.5.3): the
    /// subject with its prefix marker removed, or an entry ID in place of a stored one. `isCalculated(id:)` says
    /// which. Throws if the structures that say where the value is can't be read.
    public func location(id: UInt16) throws -> ValueLocation? {
        return try source.location(id: id)
    }

    /// Whether `getProperty` returns a value PstReader calculates ([MS-PST] 2.5.3), rather than the stored value
    /// as it is: from the stored value, such as the subject without its prefix marker, or in its place.
    public func isCalculated(id: UInt16) -> Bool {
        return overrides[id] != nil || unlistedFactories[id] != nil
    }

    /// The property's value, or nil if the object doesn't have it. Throws if the value can't be read.
    public func getProperty(id: UInt16) throws -> Any? {
        if let cachedProperty = lock.withLock({ cachedProperties[id] }) {
            return cachedProperty
        }

        // Read outside the lock, since reading one property can read others. Two threads reading the same
        // property at once both read it, and get equal values.
        let value: Any?
        if let factory = overrides[id] ?? unlistedFactories[id] {
            value = try factory()
        } else if source.contains(id: id) {
            value = try source.value(id: id)
        } else {
            value = nil
        }

        lock.withLock { cachedProperties[id] = value }
        return value
    }
}

private extension Array where Element == UInt16 {
    /// Merges two ascending arrays that have no ID in common.
    func merged(with other: [UInt16]) -> [UInt16] {
        var result: [UInt16] = []
        result.reserveCapacity(count + other.count)
        var i = 0
        var j = 0
        while i < count && j < other.count {
            if self[i] < other[j] {
                result.append(self[i])
                i += 1
            } else {
                result.append(other[j])
                j += 1
            }
        }
        result.append(contentsOf: self[i...])
        result.append(contentsOf: other[j...])
        return result
    }
}
