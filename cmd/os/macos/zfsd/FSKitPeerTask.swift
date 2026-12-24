// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation
import LightweightCodeRequirements
import Security

@_cdecl("fskit_peer_task_matches")
func fskitPeerTaskMatches(_ token: UnsafePointer<audit_token_t>?,
                         _ team: UnsafePointer<CChar>?, _ identifier: UnsafePointer<CChar>?,
                         _ hash: UnsafePointer<UInt8>?, _ hashSize: Int) -> Bool {
    guard let team, let team = String(validatingCString: team), !team.isEmpty,
          let identifier, let identifier = String(validatingCString: identifier), !identifier.isEmpty,
          let hash, hashSize == 20 else { return false }
    let task: SecTask?
    if let token {
        guard audit_token_to_pid(token.pointee) > 0 else { return false }
        task = SecTaskCreateWithAuditToken(nil, token.pointee)
    } else {
        task = SecTaskCreateFromSelf(nil)
    }
    guard let task else { return false }

    do {
        let identity = try ProcessCodeRequirement.allOf {
            TeamIdentifier(team)
            SigningIdentifier(identifier)
            CodeDirectoryHash(Data(bytes: hash, count: hashSize))
            ProcessCodeSigningFlags.isSuperset(of: [.isSigned, .isDynamicallyValid, .isHardenedRuntimeEnforced])
        }
        let debugged = try ProcessCodeRequirement.allOf {
            ProcessCodeSigningFlags.isSuperset(of: .isDebugged)
        }
        return try SecTaskValidateForRequirement(task: task, requirement: identity) &&
            !SecTaskValidateForRequirement(task: task, requirement: debugged)
    } catch {
        return false
    }
}
