//
//  BTH.swift
//  
//
//  Created by Hugh Bellamy on 27/09/2020.
//

import DataStream

internal protocol BTH: Sendable {
    /// The sizes of a record's key and data, which the BTH's header must give ([MS-PST] 2.3.2.1).
    static func sizes(type: PstFileType) -> (cbKey: UInt8, cbEnt: UInt8)

    init(dataStream: inout DataStream, type: PstFileType) throws
}
