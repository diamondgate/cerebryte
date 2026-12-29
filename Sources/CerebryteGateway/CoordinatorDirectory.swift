import CerebryteAPI
import CerebryteSessionClient
import Foundation
import Logging

// The one place the gateway uses the control API's generated client, whose names are those of the gateway's own API.

/// The signed directory, read inside the gateway's session with the coordinator (docs/spec/gateway.md, "Roster"): the
/// control API's `readDirectory`, through its generated client carried by the session. Past the roster's bound, the
/// session client catches up outside a session first, through its carrier.
func coordinatorDirectory(in session: SessionClient, serverURL: URL, logger: Logger) -> any DirectoryCarrier {
  APICarrier(
    api: Client(serverURL: serverURL, transport: SessionClientTransport(client: session)), logger: logger)
}
