// SPDX-License-Identifier: AGPL-3.0-or-later
#include "../ezorsia/NativeShopActionProtocol.h"

#include <cassert>
#include <string>
#include <vector>

int main() {
    using namespace BeiDouBridge::NativeShopAction;
    const std::string id = "0123456789abcdef0123456789abcdef";
    Request request;
    assert(Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 2 50 123456789", request));
    assert(request.direction == Direction::Buy && request.target == 0 && request.price == 50);
    assert(request.windowTokenA == 16 && request.windowTokenB == 32);
    assert(!Expired(request, 123456788) && Expired(request, 123456789));
    std::vector<unsigned char> payload;
    assert(Payload(request, payload));
    assert((payload
            == std::vector<unsigned char>{0x3d, 0x00, 0x00, 0x00, 0x00, 0x80, 0x84, 0x1e, 0x00, 0x02, 0x00, 0x32, 0x00,
                                          0x00, 0x00}));

    assert(Parse("1 instance run " + id + " 7 123 4096 16 32 11100 1 4000000 3 2 0 123456789", request));
    assert(request.direction == Direction::Sell && request.target == 3 && request.price == 0);
    assert(Payload(request, payload));
    assert((payload == std::vector<unsigned char>{0x3d, 0x00, 0x01, 0x03, 0x00, 0x00, 0x09, 0x3d, 0x00, 0x02, 0x00}));

    assert(!Parse("1 instance run bad 7 123 4096 16 32 11100 0 2000000 0 1 50 1", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 2 2000000 0 1 50 1", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 0 50 1", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 32768 1 50 1", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 1 4000000 3 1 1 1", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 5000000 0 1 50 1", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 1 50 0", request));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 1 50 1 extra", request));

    RequestGuard guard;
    assert(guard.Consume(id));
    assert(!guard.Consume(id));
}
