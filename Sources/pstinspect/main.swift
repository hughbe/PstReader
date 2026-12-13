//
//  main.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import PstInspectCore

let status = PstInspect.run(Array(CommandLine.arguments.dropFirst()), output: { text in
    FileHandle.standardOutput.write(text.data(using: .utf8)!)
}, error: { text in
    FileHandle.standardError.write(text.data(using: .utf8)!)
})
exit(status.rawValue)
