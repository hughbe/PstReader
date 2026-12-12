//
//  PropertiesReader.swift
//  
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import Foundation

public class PropertiesReader {
    public init(propertyFactories: [UInt16: () throws -> Any?]) {
        self.propertyFactories = propertyFactories
        self.unlistedFactories = [:]
    }

    internal init(propertyFactories: [UInt16: () throws -> Any?], unlistedFactories: [UInt16: () throws -> Any?]) {
        self.propertyFactories = propertyFactories
        self.unlistedFactories = unlistedFactories
    }
    
    private var propertyFactories: [UInt16: () throws -> Any?]
    /// [MS-PST] 2.5.3.4: calculated properties whose List behavior is NEVER. They can be read with
    /// getProperty, but getAllProperties and descriptions leave them out.
    private var unlistedFactories: [UInt16: () throws -> Any?]
    private var cachedProperties: [UInt16: Any?] = [:]
    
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
        properties.reserveCapacity(propertyFactories.count)

        for (id, factory) in propertyFactories {
            do {
                properties[id] = try factory()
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
        properties.reserveCapacity(propertyFactories.count)

        for (id, factory) in propertyFactories {
            do {
                properties[id] = try factory()
            } catch {
                properties[id] = "<unreadable: \(error)>"
            }
        }

        return properties
    }

    /// Whether the property is present, without reading it.
    public func hasProperty(id: UInt16) -> Bool {
        return propertyFactories[id] != nil || unlistedFactories[id] != nil
    }

    /// Returns a reader with these properties plus `overrides`, which replace any property with the
    /// same ID, and `unlisted`, which can be read but aren't listed.
    internal func adding(_ overrides: [UInt16: () throws -> Any?], unlisted: [UInt16: () throws -> Any?] = [:]) -> PropertiesReader {
        return PropertiesReader(propertyFactories: propertyFactories.merging(overrides) { $1 },
                                unlistedFactories: unlistedFactories.merging(unlisted) { $1 })
    }

    internal func factory(id: UInt16) -> (() throws -> Any?)? {
        return propertyFactories[id] ?? unlistedFactories[id]
    }

    public func getProperty(id: UInt16) throws -> Any? {
        if let cachedProperty = cachedProperties[id] {
            return cachedProperty
        }
        
        guard let propertyFactory = propertyFactories[id] ?? unlistedFactories[id] else {
            cachedProperties[id] = nil
            return nil
        }
        
        let value = try propertyFactory()
        cachedProperties[id] = value
        return value
    }
}
