/// Fail closed until the transport target is present.
public actor WirelessLink: PhoneLink {
    public init() {}
    public func discover() -> AsyncStream<[Candidate]> { AsyncStream { $0.finish() } }
    public func pair(_ request: PairRequest) throws { throw Problem.missingADB }
    public func connect(_ endpoint: Endpoint, expectedID: String?) throws -> Session { throw Problem.missingADB }
    public func write(_ frame: TextFrame, in session: Session) throws -> Ack { throw Problem.missingADB }
    public func close(_ session: Session) {}
    public func shutdown() {}
}
