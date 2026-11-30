// SPDX-License-Identifier: AGPL-3.0-or-later
#include "../ezorsia/NativeShopActionProtocol.h"

#include <cassert>
#include <map>
#include <string>
#include <utility>
#include <vector>

int main() {
    using namespace BeiDouBridge::NativeShopAction;
    const std::string id = "0123456789abcdef0123456789abcdef";
    const std::string subject = "11111111111111111111111111111111";
    const std::string dominator = "22222222222222222222222222222222";
    Request request;
    assert(Parse("3 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 2 50 0 - 0 - 123456789", request));
    assert(request.direction == Direction::Buy && request.target == 0 && request.price == 50);
    assert(request.windowTokenA == 16 && request.windowTokenB == 32);
    assert(!Expired(request, 123456788) && Expired(request, 123456789));
    std::vector<unsigned char> payload;
    assert(Payload(request, payload));
    assert((payload
            == std::vector<unsigned char>{0x3d, 0x00, 0x00, 0x00, 0x00, 0x80, 0x84, 0x1e, 0x00, 0x02, 0x00, 0x32, 0x00,
                                          0x00, 0x00}));

    assert(Parse("2 instance run " + id + " 7 123 4096 16 32 11100 1 4000000 3 2 0 0 123456789", request));
    assert(request.direction == Direction::Sell && request.target == 3 && request.price == 0);
    assert(Payload(request, payload));
    assert((payload == std::vector<unsigned char>{0x3d, 0x00, 0x01, 0x03, 0x00, 0x00, 0x09, 0x3d, 0x00, 0x02, 0x00}));
    assert(Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 4000000 3 2 19 0 - 0 - 123456789", request));
    assert(request.price == 19 && ExceedsProceedsLimit(request, 10));
    assert(!ExceedsProceedsLimit(request, 9));
    request.price = UINT32_MAX;
    request.count = 1000;
    assert(!ExceedsProceedsLimit(request, UINT32_MAX / 1000));
    assert(ExceedsProceedsLimit(request, UINT32_MAX / 1000 + 1));
    assert(Payload(request, payload));
    assert((payload == std::vector<unsigned char>{0x3d, 0x00, 0x01, 0x03, 0x00, 0x00, 0x09, 0x3d, 0x00, 0xe8, 0x03}));

    assert(Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 1060013 3 1 0 0 " + subject + " -5 " + dominator
                     + " 123456789",
                 request));
    assert(request.EquipmentGuarded() && request.subjectFingerprint == subject && request.dominatorSlot == -5
           && request.dominatorFingerprint == dominator);
    std::map<std::int32_t, std::pair<std::uint32_t, std::string>> equipment{{3, {1060013, subject}},
                                                                            {-5, {1060014, dominator}}};
    const auto capture = [&](std::int32_t slot, std::uint32_t& item, std::string& fingerprint) {
        const auto found = equipment.find(slot);
        if (found == equipment.end()) return false;
        item = found->second.first;
        fingerprint = found->second.second;
        return true;
    };
    assert(MatchEquipmentGuard(request, capture) == EquipmentGuardResult::Match);
    equipment[3] = {1060013, "33333333333333333333333333333333"};
    assert(MatchEquipmentGuard(request, capture) == EquipmentGuardResult::SubjectChanged);
    equipment[3] = {1060013, subject};
    equipment[-5] = {1060014, "44444444444444444444444444444444"};
    assert(MatchEquipmentGuard(request, capture) == EquipmentGuardResult::DominatorChanged);

    assert(!Parse("2 instance run bad 7 123 4096 16 32 11100 0 2000000 0 1 50 0 1", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 2 2000000 0 1 50 0 1", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 0 50 0 1", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 32768 1 50 0 1", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 1 4000000 3 1 1 0 1", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 0 5000000 0 1 50 0 1", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 1 50 0 0", request));
    assert(!Parse("2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 1 50 0 1 extra", request));
    assert(!Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 1060013 3 1 0 0 " + subject + " 0 - 123456789",
                  request));
    assert(!Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 1060013 3 2 0 0 " + subject + " -5 " + dominator
                      + " 123456789",
                  request));
    assert(!Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 2060013 3 1 0 0 " + subject + " -5 " + dominator
                      + " 123456789",
                  request));
    assert(!Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 1060013 0 1 0 0 " + subject + " -5 " + dominator
                      + " 123456789",
                  request));
    assert(!Parse("3 instance run " + id + " 7 123 4096 16 32 11100 1 1060013 3 1 0 0 " + subject + " 5 " + dominator
                      + " 123456789",
                  request));

    assert(Parse("2 instance run " + id + " 7 123 4096 16 32 11100 0 1452001 1 1 10000 1 123456789", request));
    assert(request.buyTab == 1 && request.target == 1);
    Request packet;
    assert(!MappedBuyTarget(request, 0, 23, packet));
    assert(!MappedBuyTarget(request, 1, 32768, packet));
    assert(MappedBuyTarget(request, 1, 23, packet));
    assert(Payload(packet, payload) && payload[3] == 23 && payload[4] == 0);
    assert(request.target == 1);
    assert(ValidBuyList(1, 1, 0x1000, 9, 1, 0x48));
    assert(!ValidBuyList(1, 0, 0x1000, 9, 1, 0x48));
    assert(!ValidBuyList(1, 1, 0x1000, 4097, 1, 0x48));
    assert(!ValidBuyList(1, 1, 0x1000, 1, 1, 0x48));
    assert(!ValidBuyList(1, 1, 0xfffffff0, 2, 1, 0x48));
    assert(!Parse("1 instance run " + id + " 7 123 4096 16 32 11100 0 1452001 1 1 10000 123456789", request));

    RequestGuard guard;
    assert(guard.Consume(id));
    assert(!guard.Consume(id));
}
