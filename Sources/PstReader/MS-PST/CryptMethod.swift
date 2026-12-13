//
//  CryptMethod.swift
//  
//
//  Created by Hugh Bellamy on 16/09/2020.
//

/// [MS-PST] 2.2.2.6 HEADER, bCryptMethod: Encoding method for external data blocks.
public enum CryptMethod: UInt8, Sendable {
    /// NDB_CRYPT_NONE: Unencoded blocks.
    case none = 0x00
    
    /// NDB_CRYPT_PERMUTE: Permutation encoding (section 5.1).
    case permute = 0x01
    
    /// NDB_CRYPT_CYCLIC: Cyclic encoding (section 5.2).
    case cyclic = 0x02
    
    /// NDB_CRYPT_EDPCRYPTED: Windows Information Protection encryption.
    case windowsInformationProtection = 0x10
}
