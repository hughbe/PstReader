//
//  DataStream+Seek.swift
//
//
//  Offsets read from a damaged file can point anywhere. DataStream's position setter traps on an
//  out-of-range value, so every seek goes through here and throws instead.
//

import DataStream

extension DataStream {
    /// Moves to `position`, throwing if it's outside the stream.
    internal mutating func seek(to position: Int) throws {
        guard position >= 0 && position <= count else {
            throw DataStreamError.noSpace(position: position, count: 0)
        }

        self.position = position
    }
}
