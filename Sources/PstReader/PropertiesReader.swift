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
    }
    
    private var propertyFactories: [UInt16: () throws -> Any?]
    private var cachedProperties: [UInt16: Any?] = [:]
    
    public func getAllProperties() throws -> [UInt16: Any?] {
        var properties: [UInt16: Any] = [:]
        properties.reserveCapacity(propertyFactories.count)
        
        for entry in propertyFactories.sorted(by: { $0.key < $1.key }) {
            properties[entry.key] = try entry.value()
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
        return propertyFactories[id] != nil
    }

    /// Returns a reader with these properties plus `overrides`, which replace any property with the
    /// same ID.
    internal func adding(_ overrides: [UInt16: () throws -> Any?]) -> PropertiesReader {
        return PropertiesReader(propertyFactories: propertyFactories.merging(overrides) { $1 })
    }

    internal func factory(id: UInt16) -> (() throws -> Any?)? {
        return propertyFactories[id]
    }

    public func getProperty(id: UInt16) throws -> Any? {
        if let cachedProperty = cachedProperties[id] {
            return cachedProperty
        }
        
        guard let propertyFactory = propertyFactories[id] else {
            cachedProperties[id] = nil
            return nil
        }
        
        let value = try propertyFactory()
        cachedProperties[id] = value
        return value
    }
}
