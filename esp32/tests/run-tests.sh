#!/bin/sh
# Host tests for the ESP32 console predicates. Dev machine only, never flashed.
set -e
cd "$(dirname "$0")"
g++ -std=c++11 -Wall -Wextra -O1 -o /tmp/esp32-logic-test logic_test.cpp
/tmp/esp32-logic-test
