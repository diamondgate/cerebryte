import CerebryteCore
import CerebryteWorker
import Testing

@Test(.timeLimit(.minutes(1))) func workerReportsEngineVersion() {
  #expect(WorkerIdentity().version == CerebryteVersion.current)
}
