// SPDX-License-Identifier: AGPL-3.0-or-later
#include "FollowFindProtocol.h"
#include <cassert>
using namespace BeiDouBridge::FollowFindProtocol;

int main() {
    Identity request, active;
    assert(ParseIdentity("id=run_1-2\ntarget=Owner\n", request));
    assert(ParseIdentity("target=Owner\r\nid=run_1-2\r\n", active));
    assert(Matches(request, active));
    const std::string header = "id=run_1-2\ntarget=Owner\nstatus=";
    assert(LocationResult(request, 100, 1, 200) == header + "located\nfrom=100\ngoal=200\n");
    assert(LocationResult(request, 100, 1, 100) == header + "same_map\n");
    assert(LocationResult(request, 100, 1, 0) == header + "invalid\n");
    assert(LocationResult(request, 100, 1, 999999999) == header + "invalid\n");
    assert(LocationResult(request, 100, 3, 200) == header + "different_channel\n");
    assert(LocationResult(request, 100, 2, 200) == header + "cash_shop\n");
    assert(LocationResult(request, 100, 0, 200) == header + "itc\n");
    assert(LocationResult(request, 100, 4, 200) == header + "invalid\n");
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
    FindFlight flight;
    assert(flight.Begin("Owner", 100));
    const auto first = flight.generation;
    assert(!flight.Accept("Owner", 101)); // queued, not actually sent
    assert(!flight.Current(first, 8101));
    flight.Finish(true, 8101); // expired before sending: no ambiguity
    assert(flight.Begin("Owner", 9000));
    assert(!flight.Current(first, 9001)); // old queued request cannot send
    flight.sent = true;
    assert(flight.Accept("Owner", 17000));
    assert(!flight.Accept("Owner", 17001)); // late packet and late consumption
    assert(flight.Expired(17001));
    flight.Finish(true, 17001);
    assert(!flight.Begin("Owner", 18000)); // still within cooldown
    assert(flight.Begin("Owner", 27002));  // cooldown elapsed: explicit retry allowed
    flight.Finish(false, 27002);
    assert(flight.Begin("Other", 27003));
    flight.sent = true;
    flight.Finish(true, 27003); // cancelled after send taints target briefly
    assert(!flight.Begin("Other", 27004));
    assert(flight.Begin("Third", 27005));
    flight.Finish(true, 27005); // cancelled while queued does not taint
    assert(flight.Begin("Third", 27006));
    flight.sent = true;
    assert(!flight.Accept("Owner", 27007));
    assert(flight.Accept("Third", 27007));
    flight.Finish(false);
    assert(flight.Begin("Third", 27008));
    for (const auto* invalid : {"", "id=a\n", "id=a\ntarget=\n", "id=a\nid=b\ntarget=x\n", "id=a\ntarget=x\ntarget=y\n",
                                "id=bad\"\ntarget=x\n", "id=a\ntarget=x\nunknown=y\n", "id=a\ntarget=x\rgarbage\n"}) {
        Identity parsed;
        assert(!ParseIdentity(invalid, parsed));
    }
}
