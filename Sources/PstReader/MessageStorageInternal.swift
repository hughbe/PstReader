//
//  MessageStorageInternal.swift
//  
//
//  Created by Hugh Bellamy on 28/09/2020.
//

import MAPI

internal protocol MessageStorageInternal: MessageStorage {
    var properties: PropertiesReader { get }
    var file: PstFile { get }
}

extension MessageStorageInternal {
    /// Every property as text, for `description`. A property that can't be read is shown as its
    /// error, so describing damaged data never traps.
    internal var propertiesDescription: String {
        return propertiesString(properties: properties.describableProperties(), namedProperties: file.namedProperties?.properties)
    }

    /// The property's value as `T`, or nil if the object doesn't have it, it can't be read, or it isn't a `T`.
    public func getProperty<T>(id: UInt16) -> T? {
        return try? properties.getProperty(id: id) as? T
    }

    /// The named property's value as `T`, or nil if the file doesn't map the name to an ID, the object doesn't
    /// have it, it can't be read, or it isn't a `T`.
    public func getProperty<T>(name: NamedProperty) -> T? {
        guard let id = file.namedProperties?.dictionary[name] else {
            return nil
        }
        
        return getProperty(id: 0x8000 + id)
    }
}
