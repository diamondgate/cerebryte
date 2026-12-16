import CerebryteCore
import CerebryteWorker
import Testing

@Test func workerReportsEngineVersion() {
  #expect(WorkerIdentity().version == CerebryteVersion.current)
}
