#!/bin/sh
# Runs every server test that needs no running game server, database or
# network. Usage (from anywhere): server/test/run_unit.sh
# Needs a built skynet (make -C server/skynet linux) for its Lua interpreter;
# the media test also needs ffmpeg, python3-pil and python3-boto3.
#
# The *_wss_test.py files and rtc_billing_e2e.py are NOT run here: they
# connect to the live server and are for manual checks after a deploy.
set -e
cd "$(dirname "$0")/../.."
LUA="${LUA:-$(pwd)/server/skynet/3rd/lua/lua}"

# Rule engines: run from the repository root (shared cases in testdata/).
for t in run_rules test_durak test_mongol13; do
  "$LUA" "server/test/$t.lua"
done

# Service logic against a mocked skynet: run from server/.
cd server
for t in test_thousand test_chat_json test_chat_service test_durak_room \
    test_m13_room test_thousand_room test_room_dissolve test_room_rules_v2 \
    test_rtc_grant test_simultaneous_decisions test_turn_duration; do
  "$LUA" "test/$t.lua"
done

python3 test/test_r2_media.py
(cd rtc && python3 test_token_server.py)
echo "UNIT PASS"
