#!/usr/bin/env bash

# These test targets use in-memory state or per-test temporary directories.
# Keep shared brokers, supervised Runtimes, and other process fixtures in the
# serial complement. Add targets here only after qualifying their isolation.
parallel_test_filter='^(GnosticKitTests|GnosticRLMTests)[./]'
