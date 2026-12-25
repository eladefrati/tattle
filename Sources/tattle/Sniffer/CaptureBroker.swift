import CPacketCapture
import Foundation

/// The packet-access broker (ADR-0003): a root launch daemon that opens a capture device
/// for a program carrying this app's signature. This is what the app knows about it: where
/// it lives, and how to ask it for a descriptor. Installing and removing it is in
/// CaptureBrokerInstall.swift.
enum CaptureBroker {
    static let label = "io.github.eladefrati.tattle.capture-broker"
    static var plistPath: String { Layout.system.plistPath }

    /// Where the broker answers: a Mach service launchd holds for its job, under the job's label.
    struct Service: Equatable, Sendable {
        let name: String
        /// Looked up in launchd's system domain, where only root can register a name, so no
        /// process of the user can stand in for the broker. Tests' agents live in the user's
        /// domain and are looked up there.
        let privileged: Bool

        static let system = Service(name: label, privileged: true)
    }

    enum RequestError: Error, Equatable {
        /// The broker did not accept this app: a rebuilt ad-hoc app, or someone else's. It
        /// answers the same when its check of the app took too long, which the next try may pass.
        case refused
        case badRequest
        case openFailed(errno: Int32)
        /// The broker could not be reached.
        case transport(errno: Int32)
        /// Nothing was asked: this process could not drop the exception ports it was launched
        /// with, and one that kept them is not to hold a descriptor (ADR-0003).
        case notAsked

        var text: String {
            switch self {
            case .refused: "the packet-access broker did not accept this copy of Tattle. Tattle is trying again; remove packet access and install it again only if this stays"
            case .badRequest: "the packet-access broker rejected the request"
            case .openFailed(let code): "the packet-access broker could not open a capture device: \(String(cString: strerror(code)))"
            case .transport(let code): "the packet-access broker did not answer: \(String(cString: strerror(code)))"
            case .notAsked: "Tattle did not ask the packet-access broker, because it could not drop the exception ports it was launched with; quit Tattle and open it again"
            }
        }
    }

    /// The longest a request waits for the broker, retry included.
    static let requestTimeout = TimeInterval(TATTLE_BROKER_TIMEOUT_MS) / 1000

    /// launchd holds the installed broker's job; looking does not start it.
    static var isReachable: Bool { isRegistered(.system) }

    static func isRegistered(_ service: Service) -> Bool { tattle_broker_is_registered(service.name) != 0 }

    // MARK: Request

    /// Asks the installed broker for a capture descriptor bound to `interface`.
    static func request(interface: String, service: Service = .system) throws -> Int32 {
        var status: Int32 = -1
        var code: Int32 = 0
        let fd = tattle_broker_request(service.name, service.privileged ? 1 : 0, interface, &status, &code)
        if fd >= 0 { return fd }
        switch status {
        case 1: throw RequestError.refused
        case 2: throw RequestError.badRequest
        case 3: throw RequestError.openFailed(errno: code)
        // On this side EPERM has one source: the launch-time drop failed, before any request.
        default: throw status == -1 && code == EPERM ? RequestError.notAsked : RequestError.transport(errno: code)
        }
    }
}
