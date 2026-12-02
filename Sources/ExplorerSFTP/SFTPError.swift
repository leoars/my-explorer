// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What can go wrong with an SFTP connection, in terms the app can tell the person.
public enum SFTPError: Error, Equatable, Sendable {
    /// The server's reply did not follow the protocol.
    case badReply
    /// Every way of signing in was refused (name, password or key).
    case authenticationFailed
    /// The server's key is not the one kept for it: the connection is stopped.
    case hostKeyChanged(expected: String, found: String)
    /// The person did not trust the server's key the first time.
    case hostKeyRejected
    /// The server answered with an error status (SSH_FX_*).
    case status(SFTPStatusCode?, message: String)
    case connectionLost
    /// Nothing answered at that address and port (the name is unknown, or the port is closed).
    case unreachable
    /// The server closed the connection before saying anything: it may be refusing new
    /// connections for a while (OpenSSH does, after a refused or abandoned attempt).
    case closedBeforeGreeting
    case timedOut
    case cancelled
}
