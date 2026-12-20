import CerebryteCore
import CerebryteWorker
import Testing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func workerReportsEngineVersion() {
  #expect(WorkerIdentity().version == CerebryteVersion.current)
}
