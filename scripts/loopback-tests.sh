# shellcheck shell=bash
# Canonical list of the real-loopback QUIC / real-socket helper tests.
#
# These establish real loopback sessions and have been repeatedly observed to
# hang on GitHub-hosted macos-26 runners (see
# docs/reports/2026-12-25-ci-hosted-vs-loopback.md). GitHub-hosted CI skips
# them and runs the deterministic suite; run them on a local Mac or a
# self-hosted runner with:
#
#   ./scripts/test-loopback.sh
#
# Do not duplicate this list in workflows: ci.yml and test-loopback.sh both
# source this file.

BOLTKVM_LOOPBACK_TEST_REGEX='testQUICListenerSurvivesSessionCloseAndAcceptsReconnect|testQUICStreamErrorPreservesOriginalErrorAndLogsStructuredContext|testQUICConcurrentControlSendersKeepNonceOrder|testQUICLoopbackFourStreamsConcurrent|testHalfPacketAndBurstOverRealSocketStayFramed|testBulkFloodDoesNotHeadOfLineBlockControl|testMultiStreamIdleLanesSurviveAndFatalCloseExitsFast|testWrongKeyHandshakeRejectedOverQUIC|testClientConnectorCompletesQUICHandshake|testQUICListenerSkipsClosedEngineInReadyQueue|testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup'
