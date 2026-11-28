// SPDX-License-Identifier: AGPL-3.0-or-later
#include "FollowFindProtocol.h"
#include <cassert>
using namespace BeiDouBridge::FollowFindProtocol;

int main() {
    Identity request, active;
    assert(ParseIdentity("id=run_1-2\ntarget=Owner\n", request));
    assert(ParseIdentity("target=Owner\r\nid=run_1-2\r\n", active));
    assert(Matches(request, active));
    assert(CanSend(request, active, true, 8000, 100, 100));
    assert(!CanSend(request, active, false, 0, 100, 100));
    assert(!CanSend(request, active, true, 8001, 100, 100));
    assert(!CanSend(request, active, true, 0, 100, 101));
    assert(!CanSend(request, active, true, 0, 0, 0));
    active.id = "run_1-3";
    assert(!CanSend(request, active, true, 0, 100, 100));
    active = request;
    active.target = "Other";
    assert(!CanSend(request, active, true, 0, 100, 100));
    for (const auto* invalid : {"", "id=a\n", "id=a\ntarget=\n", "id=a\nid=b\ntarget=x\n", "id=a\ntarget=x\ntarget=y\n",
                                "id=bad\"\ntarget=x\n", "id=a\ntarget=x\nunknown=y\n", "id=a\ntarget=x\rgarbage\n"}) {
        Identity parsed;
        assert(!ParseIdentity(invalid, parsed));
    }
}
