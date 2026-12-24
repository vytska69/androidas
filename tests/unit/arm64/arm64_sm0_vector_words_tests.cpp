// SPDX-License-Identifier: GPL-2.0-or-later
/* What the SVE and SVE2 words outside streaming mode compute
 * (cpu/arm64/detail/sm0_vector.hpp), without an engine:
 *
 * - every kind of word the function executes, at least one of each, gives
 *   from 64 states the registers, predicates, flags, FPSR, memory and fault
 *   address that an independent implementation of the architecture gave;
 * - predication, tail elements, flags and faults of chosen words, stated
 *   here, among them what that implementation leaves out or gets wrong; and
 * - words that are reserved, belong to another family or are not implemented
 *   are refused, and executing one changes nothing.
 *
 * How the engines run the words is the arm64-sm0-vector test's matter. */
#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/detail/sm0_vector.hpp"
#include "cpu/arm64/detail/sm0_vector_length.hpp"
#include "require.hpp"

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>

namespace {

using ::uml::cpu::arm64::CpuState;
using ::uml::memory::MemoryAccess;
using ::uml::testing::require;
namespace detail = ::uml::cpu::arm64::detail;

constexpr std::uint64_t region = 0x1000'0000U;
constexpr std::size_t region_size = 0x2000U;
constexpr unsigned states_per_word = 64;

[[nodiscard]] std::uint64_t next(std::uint64_t &seed) noexcept
{
	std::uint64_t value = seed += 0x9e37'79b9'7f4a'7c15U;
	value = (value ^ (value >> 30U)) * 0xbf58'476d'1ce4'e5b9U;
	value = (value ^ (value >> 27U)) * 0x94d0'49bb'1331'11ebU;
	return value ^ (value >> 31U);
}

/* Two guest pages with nothing around them. */
class Region final : public detail::Sm0Memory {
public:
	std::byte *translate(std::uint64_t address,
		MemoryAccess access) noexcept override
	{
		last_access = access;
		if (address < region || address >= region + region_size)
			return nullptr;
		return reinterpret_cast<std::byte *>(words.data()) +
			(address - region);
	}
	void stored(std::byte *, std::size_t size) noexcept override
	{
		bytes_stored += size;
	}
	void fill(std::uint64_t seed) noexcept
	{
		for (auto &word : words)
			word = next(seed);
	}
	[[nodiscard]] std::uint64_t digest() const noexcept
	{
		std::uint64_t hash = 1;
		for (const auto word : words) {
			hash = (hash ^ word) * 0x100'0000'01b3U;
			hash ^= hash >> 29U;
		}
		return hash;
	}

	alignas(64) std::array<std::uint64_t, region_size / 8U> words{};
	std::size_t bytes_stored{};
	MemoryAccess last_access{MemoryAccess::read};
};

/* Element values near what the instructions distinguish: the limits of the
 * integers, and the floating-point classes. */
[[nodiscard]] std::uint64_t element(std::uint64_t &seed, unsigned width,
	bool floating) noexcept
{
	const std::uint64_t random = next(seed);
	const std::uint64_t top = std::uint64_t{1} << (width - 1U);
	if (floating) {
		const unsigned fraction = width == 16U ? 10U : width == 32U ? 23U : 52U;
		const std::uint64_t exponents = (top - 1U) &
			~((std::uint64_t{1} << fraction) - 1U);
		const std::uint64_t sign = (random >> 8U) & 1U ? top : 0U;
		/* The exponent of 1.0. */
		const std::uint64_t one = exponents & (exponents >> 1U);
		switch (random & 7U) {
		case 0: return sign;
		case 1: return sign | exponents;
		case 2: return sign | exponents | ((random >> 12U) & 0x3ffU);
		case 3: return sign | ((random >> 12U) & 0x3ffU);
		case 4: return random >> (64U - width);
		default:
			return (sign | one) +
				(((random >> 16U) & 0xfffU) << (fraction - 9U));
		}
	}
	switch (random & 7U) {
	case 0: return 0;
	case 1: return ~std::uint64_t{0};
	case 2: return top;
	case 3: return top - 1U;
	case 4: return (random >> 8U) % (width * 2U);
	default: return next(seed);
	}
}

/* State number `number` for `word`. X28 is the same in all, and the words
 * leave it alone. */
void prepare(CpuState &cpu, Region &memory, std::uint32_t word,
	unsigned number)
{
	std::uint64_t seed = (std::uint64_t{word} << 32U) | number;
	const bool accesses = (word >> 31U) != 0U;
	const bool floating = (word >> 25U) == 0x32U;
	const unsigned n = (word >> 5U) & 31U;
	const unsigned m = (word >> 16U) & 31U;
	for (auto &vector : cpu.vectors) {
		const unsigned size = next(seed) % 4U;
		const unsigned bytes = 1U << (floating && size == 0U ? 2U : size);
		for (unsigned at = 0; at < 16U; at += bytes) {
			const std::uint64_t value = element(seed, bytes * 8U, floating);
			std::memcpy(vector.bytes.data() + at, &value, bytes);
		}
	}
	for (auto &predicate : cpu.sve_predicates) {
		const std::uint64_t random = next(seed);
		predicate = static_cast<std::uint16_t>((random & 3U) == 0U ? 0xffffU :
			(random & 15U) == 1U ? 0U : random >> 16U);
	}
	for (auto &x : cpu.registers)
		x = element(seed, (number & 1U) != 0U ? 64U : 32U, false);
	if ((number & 2U) != 0U)
		cpu.registers[m % 31U] = cpu.registers[n % 31U] + next(seed) % 40U -
			20U;
	cpu.sp = region + 0x800U;
	cpu.nzcv = static_cast<std::uint32_t>(next(seed) & 15U) << 28U;
	cpu.tbi_enabled = true;
	if (floating && (number & 1U) != 0U)
		cpu.fpcr = static_cast<std::uint32_t>(next(seed)) & 0x07c8'0000U;
	if (accesses) {
		/* The scalar and the vector base are in the pages, near the end of
		 * the last for loads, and the offsets are small. */
		const std::uint64_t near = (word >> 30U) == 2U && number % 8U == 0U ?
			region_size - 8U : 0xf00U;
		cpu.registers[m % 31U] = next(seed) % 32U;
		cpu.registers[n % 31U] = region + near + next(seed) % 256U;
		const bool wide = (number & 2U) != 0U;
		for (const bool base : {false, true}) {
			auto &vector = cpu.vectors[base ? n : m];
			for (unsigned at = 0; at < 16U; at += wide ? 8U : 4U) {
				const std::uint64_t value =
					(base ? region + 0xf00U : 0U) + next(seed) % 256U;
				std::memcpy(vector.bytes.data() + at, &value,
					wide ? 8U : 4U);
			}
		}
	}
	cpu.registers[28] = 0x0123'4567U;
	memory.fill(seed);
}

/* A digest of what a word left behind, built field by field. */
class Digest final {
public:
	void add(std::uint64_t value) noexcept
	{
		hash_ = (hash_ ^ value) * 0x100'0000'01b3U;
		hash_ ^= hash_ >> 32U;
	}
	void add(const CpuState &cpu, std::uint64_t memory, bool faulted,
		std::uint64_t fault_address) noexcept
	{
		add(faulted ? 1U : 0U);
		if (faulted) {
			add(fault_address);
			return;
		}
		for (const auto &vector : cpu.vectors) {
			std::array<std::uint64_t, 2> halves;
			std::memcpy(halves.data(), vector.bytes.data(), sizeof(halves));
			add(halves[0]);
			add(halves[1]);
		}
		for (const auto predicate : cpu.sve_predicates)
			add(predicate);
		for (const auto x : cpu.registers)
			add(x);
		add(cpu.sp);
		add((std::uint64_t{cpu.nzcv} << 32U) | cpu.fpsr);
		add(memory);
	}
	[[nodiscard]] std::uint32_t value() const noexcept
	{
		return static_cast<std::uint32_t>(hash_ ^ (hash_ >> 32U));
	}

private:
	std::uint64_t hash_{0xcbf2'9ce4'8422'2325U};
};

struct Expected final {
	std::uint32_t word;
	std::uint32_t digest;
};

/* The digests come from another implementation, QEMU's, at a vector length of
 * 16 bytes: random fields for each kind of word the function knows, and one
 * word of each form a compiler's Armv9 output held. WHILEWR and WHILERW are
 * below instead, because that implementation departs from the architecture for
 * a distance of less than an element. */
// clang-format off
constexpr Expected expected[] = {
	{0x0401'6082U, 0x8349'568bU}, {0x0403'e6f0U, 0x1865'11eeU},
	{0x0406'8df6U, 0xb33f'fbf0U}, {0x0407'8593U, 0xd90f'67e6U},
	{0x0409'28e0U, 0x6ea3'457aU}, {0x040a'0673U, 0xe710'bbf4U},
	{0x040a'2c15U, 0xb8bf'86ecU}, {0x040b'1543U, 0xc025'6942U},
	{0x0418'0401U, 0x7e55'5abaU}, {0x0418'2000U, 0x983f'be98U},
	{0x0418'2308U, 0x150d'97baU}, {0x0419'b976U, 0xe2ff'6da4U},
	{0x041b'0213U, 0x725c'7b65U}, {0x041b'a4a6U, 0x55af'7b44U},
	{0x041e'b600U, 0x3b13'd976U}, {0x0420'6c84U, 0x4044'5170U},
	{0x0420'bcb3U, 0xad66'18c0U}, {0x0420'bd37U, 0x3ea9'6189U},
	{0x0421'4000U, 0xd98e'0408U}, {0x0424'3b39U, 0x88fc'3c3eU},
	{0x0425'0042U, 0xab49'c3bbU}, {0x042b'3cafU, 0x8a12'a850U},
	{0x042d'30eeU, 0x05fb'919cU}, {0x042f'9444U, 0x64cb'f3a9U},
	{0x0431'65c3U, 0x635a'150aU}, {0x0432'3294U, 0x1731'26e1U},
	{0x0433'854eU, 0x621d'7fe1U}, {0x0440'0be3U, 0xcb8e'fde9U},
	{0x0440'6083U, 0xeb70'25b3U}, {0x0441'9638U, 0x5da8'0507U},
	{0x0443'12fbU, 0x54eb'67bfU}, {0x0443'9a41U, 0x2e0b'7405U},
	{0x0448'0cd7U, 0xfc91'b705U}, {0x044c'81aeU, 0x4179'71acU},
	{0x044d'083eU, 0x1653'6c52U}, {0x044f'7cecU, 0x2425'd373U},
	{0x044f'94acU, 0x5752'a6d3U}, {0x0450'a667U, 0xbc63'9720U},
	{0x0452'1f53U, 0x8a95'572bU}, {0x0453'1dfeU, 0xf2f4'add8U},
	{0x0453'8982U, 0x7087'ce04U}, {0x0454'8fe5U, 0x0099'2267U},
	{0x0455'9a3aU, 0xabd7'fd1bU}, {0x0456'a7dbU, 0xde19'd4caU},
	{0x0458'0401U, 0xb306'067cU}, {0x0458'0956U, 0xfd44'66f5U},
	{0x0458'2000U, 0x4581'9b2aU}, {0x0458'9ed7U, 0x969d'00e8U},
	{0x0459'9f55U, 0x3bf9'f6e2U}, {0x045a'1f63U, 0x50c1'46d0U},
	{0x045a'a43bU, 0xae72'845aU}, {0x0460'3001U, 0x63e5'463aU},
	{0x0460'31f4U, 0x50da'e289U}, {0x0462'3062U, 0x9efb'5373U},
	{0x0464'0063U, 0x2ebe'5ad3U}, {0x0464'974fU, 0x4efc'91e8U},
	{0x0467'0666U, 0x8291'e2e4U}, {0x046c'922eU, 0x188e'31c3U},
	{0x0472'8fb0U, 0x7c61'62aaU}, {0x0473'3cfaU, 0x220a'c2e8U},
	{0x0476'3ac4U, 0xdcf3'c8deU}, {0x0476'fea2U, 0x5217'1e6eU},
	{0x0478'1a2eU, 0x0e39'969cU}, {0x0478'6ae2U, 0x53b0'ff5dU},
	{0x047a'c3efU, 0x5237'93b9U}, {0x047b'1c08U, 0x4ecd'739eU},
	{0x047f'43e0U, 0xc5ec'ed4bU}, {0x0480'0620U, 0x91f8'9341U},
	{0x0480'2f5eU, 0x5743'81beU}, {0x0481'09a4U, 0x5976'0730U},
	{0x0481'2000U, 0x886b'4486U}, {0x0481'2021U, 0x0cbf'a1f4U},
	{0x0481'30acU, 0x7993'0dafU}, {0x0488'0020U, 0x5289'eae9U},
	{0x0488'2000U, 0x2be8'1d4dU}, {0x0489'0020U, 0xfca4'2e3fU},
	{0x0489'2000U, 0x5982'0f79U}, {0x048b'3eb2U, 0x4ac5'2461U},
	{0x048d'962fU, 0xe9ef'2a8dU}, {0x0490'30d5U, 0xe52e'63e8U},
	{0x0490'8503U, 0x3d21'cb92U}, {0x0491'8422U, 0xc270'65fcU},
	{0x0491'94b9U, 0x9256'5ac4U}, {0x0491'ad39U, 0xdf5d'24d5U},
	{0x0493'80d3U, 0x2803'e442U}, {0x0494'0e89U, 0xb1f0'e1e2U},
	{0x0495'0424U, 0x8e8b'0820U}, {0x0497'02baU, 0xa7f9'd374U},
	{0x0497'44f0U, 0x3837'74e3U}, {0x0497'8043U, 0xf604'bf2eU},
	{0x0497'8a6bU, 0x4aab'42f7U}, {0x0497'abb4U, 0xab44'10a3U},
	{0x0498'2000U, 0x207b'94bfU}, {0x0498'a2cbU, 0xfecc'f985U},
	{0x0499'0c28U, 0x8725'696eU}, {0x0499'3aedU, 0xc42a'd13bU},
	{0x049a'24e3U, 0xc971'705aU}, {0x049a'a000U, 0xb071'7cb9U},
	{0x049b'941eU, 0x20dd'5470U}, {0x049c'b90fU, 0x07d9'f424U},
	{0x049d'b3f2U, 0x716b'1833U}, {0x04a0'3020U, 0xfaa2'4377U},
	{0x04a3'32d3U, 0x9efa'f6e7U}, {0x04a4'00c6U, 0xd6c9'e726U},
	{0x04a4'4542U, 0x7440'57e8U}, {0x04a9'4d01U, 0x8462'4082U},
	{0x04aa'4800U, 0x528c'95aaU}, {0x04ac'9deeU, 0x9a93'05ebU},
	{0x04af'1344U, 0x1d17'25baU}, {0x04b0'c3e1U, 0xe54b'6eb8U},
	{0x04b1'749eU, 0x09c4'b64bU}, {0x04b1'c3e2U, 0xaca3'a9b8U},
	{0x04b4'4160U, 0xacbf'0580U}, {0x04b7'8026U, 0x904f'3394U},
	{0x04bd'6f26U, 0xe7df'603eU}, {0x04bd'70f8U, 0x24d0'fb58U},
	{0x04bf'3774U, 0xcabf'380bU}, {0x04bf'3c19U, 0x97de'1bceU},
	{0x04c0'9210U, 0x8f9a'ed74U}, {0x04c4'82bbU, 0x7226'cbd7U},
	{0x04c8'3ad0U, 0xdc3f'354fU}, {0x04c8'c900U, 0x0896'd270U},
	{0x04c9'18f4U, 0x92ab'73e9U}, {0x04cc'19c3U, 0x079e'8831U},
	{0x04d0'1314U, 0xdfde'1d6bU}, {0x04d2'b320U, 0xe4ab'42a0U},
	{0x04d3'ad07U, 0x4bd1'5ac8U}, {0x04d4'a2dbU, 0x7a95'a84eU},
	{0x04d5'0020U, 0x7631'7301U}, {0x04d5'0952U, 0xecfe'38d4U},
	{0x04d5'ad29U, 0x95e2'f5c4U}, {0x04d6'1bbdU, 0xb8ad'1d8eU},
	{0x04e0'14d3U, 0x5b27'eb9dU}, {0x04e2'a260U, 0xc2de'4fd8U},
	{0x04e3'4060U, 0x90a0'bf73U}, {0x04e8'4be2U, 0xe61e'e3edU},
	{0x04e9'ce71U, 0x04c6'2205U}, {0x04ea'4d61U, 0xefb7'48ecU},
	{0x04f0'4492U, 0x8d79'eafeU}, {0x04f4'00a2U, 0xfc16'5a15U},
	{0x04f5'631dU, 0x2e6e'207fU}, {0x04f7'3ffdU, 0x0d03'0858U},
	{0x04fd'31d5U, 0xeb24'4675U}, {0x0503'fdabU, 0x2749'33a9U},
	{0x0510'4be0U, 0x809f'fb47U}, {0x0520'3900U, 0x7e93'fa00U},
	{0x0522'6862U, 0x9148'e163U}, {0x0523'4841U, 0x46f3'8bc8U},
	{0x0525'305dU, 0x56b9'55a8U}, {0x0525'71dbU, 0x689c'6c39U},
	{0x0528'85e2U, 0x66ab'6a46U}, {0x0528'b0abU, 0xf43e'4e98U},
	{0x052c'4dc6U, 0x9c25'0e78U}, {0x052c'8337U, 0xe341'87d7U},
	{0x0530'c223U, 0xaf55'3c54U}, {0x0531'41c9U, 0x0b90'e48bU},
	{0x0538'3842U, 0x16ed'ef0aU}, {0x053b'0cbdU, 0x2aab'b287U},
	{0x0541'8a50U, 0x4e69'ec3aU}, {0x0550'4be0U, 0xe98f'c288U},
	{0x055b'd8ccU, 0xbb31'1e25U}, {0x0560'3900U, 0xdefc'd834U},
	{0x0560'516aU, 0x9c75'a8bdU}, {0x0562'456dU, 0x7f59'3d93U},
	{0x0562'4822U, 0xf42d'bf9fU}, {0x0562'61c0U, 0xd3f3'3718U},
	{0x0563'81d9U, 0xf1cb'e194U}, {0x0564'68a4U, 0x3516'bef7U},
	{0x0564'90fbU, 0x8e1d'38b3U}, {0x0568'a140U, 0xa834'382eU},
	{0x056d'836eU, 0xc0d5'dd82U}, {0x056f'229fU, 0x22e3'ac91U},
	{0x0570'2cb4U, 0x3d8f'2b1cU}, {0x0570'3a73U, 0xc0d6'200aU},
	{0x0572'3844U, 0xd02c'd965U}, {0x0573'3842U, 0xc651'2faeU},
	{0x0574'4063U, 0x85f1'9bbbU}, {0x0578'3842U, 0xef07'1b4fU},
	{0x057e'0776U, 0x0649'5d07U}, {0x0580'00c1U, 0x1080'e49eU},
	{0x0580'04e1U, 0xfebf'1781U}, {0x0583'cb5bU, 0xf2b4'65d2U},
	{0x0595'3592U, 0xe792'9e49U}, {0x05a0'3a80U, 0x32c1'e156U},
	{0x05a1'a017U, 0x8365'91eeU}, {0x05a4'38b5U, 0x6915'5770U},
	{0x05a8'a121U, 0x111c'3c99U}, {0x05ab'8404U, 0x1f7b'12feU},
	{0x05b2'3802U, 0x1e13'58ccU}, {0x05b3'3801U, 0xd542'1929U},
	{0x05b4'3be2U, 0x35b3'b2b0U}, {0x05b8'389dU, 0xc335'a5f7U},
	{0x05ba'2b07U, 0xdb3e'8a71U}, {0x05c1'110eU, 0x1aa5'aed3U},
	{0x05e0'3a4eU, 0x46c7'f891U}, {0x05e0'9c76U, 0xa397'f411U},
	{0x05e0'a667U, 0xfad8'5a4dU}, {0x05e1'98e0U, 0x1a85'e9adU},
	{0x05e5'6e94U, 0xdb65'6031U}, {0x05e5'8111U, 0xcf92'a2a3U},
	{0x05e6'99acU, 0xb488'ece4U}, {0x05e7'9d14U, 0x2749'e67cU},
	{0x05f0'b9c9U, 0x219c'd07dU}, {0x2402'08b0U, 0x3f53'bf8bU},
	{0x241f'3e60U, 0x6c83'1dd5U}, {0x2424'cdc0U, 0x0daa'1cdcU},
	{0x2426'a061U, 0x4fe9'33f3U}, {0x2441'0490U, 0x701d'f202U},
	{0x2448'4234U, 0x4472'f4caU}, {0x244c'd915U, 0x628a'e6e5U},
	{0x244d'1612U, 0xbcc0'f5d0U}, {0x2456'f44bU, 0x65ba'0d8dU},
	{0x2466'a041U, 0xe901'734fU}, {0x2480'8021U, 0x310e'e653U},
	{0x2480'a823U, 0x5a02'd2b5U}, {0x2481'8451U, 0x3d24'0f37U},
	{0x248d'bd55U, 0xb46c'8f9bU}, {0x2498'7cf1U, 0x7733'c569U},
	{0x24af'72ffU, 0xb6d5'9e75U}, {0x24c7'8a53U, 0xcc57'b50eU},
	{0x2500'4221U, 0x644f'8b76U}, {0x2500'4630U, 0x9342'4031U},
	{0x2503'4210U, 0x3085'5e59U}, {0x2508'27a4U, 0x07cf'f66fU},
	{0x2508'ed15U, 0x79bb'bb88U}, {0x2510'584bU, 0x68a9'154aU},
	{0x2516'1fd9U, 0xf0c0'3595U}, {0x2518'e3e0U, 0xf10d'0b92U},
	{0x2518'e400U, 0x1cf3'00a8U}, {0x2518'e403U, 0x54f8'c0b0U},
	{0x2520'c200U, 0x632a'b767U}, {0x2523'cc13U, 0xbc47'e21aU},
	{0x2524'ca0fU, 0x39b6'c3c2U}, {0x252b'c31eU, 0x831a'7db7U},
	{0x252c'880aU, 0xc678'9cfbU}, {0x2535'06d8U, 0x01b9'7babU},
	{0x2538'd425U, 0x66c7'51b6U}, {0x2546'858eU, 0xdfea'6a56U},
	{0x2550'c0e0U, 0xbd85'a3b0U}, {0x2550'c400U, 0x514e'67c8U},
	{0x2558'70cdU, 0x72e3'b9b6U}, {0x2558'c104U, 0x633c'3e26U},
	{0x2558'e020U, 0xa8ee'5d6cU}, {0x2558'e3e0U, 0x6d15'64c9U},
	{0x2560'd021U, 0xde89'd585U}, {0x2569'ddb7U, 0x7e4e'e903U},
	{0x256a'89d9U, 0x7466'dd8fU}, {0x256a'ce67U, 0x6a21'3b6fU},
	{0x256b'81caU, 0x2461'02baU}, {0x2578'c400U, 0x5e2e'85d2U},
	{0x2580'4001U, 0x905e'd27aU}, {0x2580'8261U, 0xa176'c8dcU},
	{0x2590'4020U, 0xf4c6'5564U}, {0x2598'e020U, 0xccc7'2f56U},
	{0x2598'e3ccU, 0x4900'7008U}, {0x2598'e3e0U, 0xd66e'fc21U},
	{0x2599'c480U, 0x6b94'012bU}, {0x25a0'8008U, 0x0e61'9b83U},
	{0x25a0'9908U, 0x3724'a0cfU}, {0x25a0'd001U, 0x7b00'0993U},
	{0x25a1'f55eU, 0x8a17'5ed2U}, {0x25a6'22a0U, 0xdb7a'd96fU},
	{0x25a6'dd8eU, 0x9024'e1bbU}, {0x25a8'1ff0U, 0x8d21'6b1fU},
	{0x25b0'd142U, 0xe580'1e8eU}, {0x25b8'c025U, 0xfea6'fa97U},
	{0x25b8'eeabU, 0x58e7'0fa5U}, {0x25c9'473eU, 0xeffe'8d36U},
	{0x25d8'e040U, 0x86d4'36a4U}, {0x25d8'e3e0U, 0x758f'5093U},
	{0x25e0'c200U, 0x1684'aa11U}, {0x25e0'e959U, 0x3361'5f91U},
	{0x25e5'e6bfU, 0x9bfa'c3a9U}, {0x25e7'ca39U, 0x8ce0'bb2bU},
	{0x25e8'd30aU, 0x7b4a'366dU}, {0x25ed'814fU, 0x55ad'7350U},
	{0x25ed'88f9U, 0x9771'e4fcU}, {0x25f9'd570U, 0x5621'5cb9U},
	{0x4402'9c11U, 0x9d1d'b4d1U}, {0x4409'982aU, 0x2abf'3e87U},
	{0x4409'adb7U, 0x4efa'8d9dU}, {0x440c'9cd9U, 0xc43d'55e5U},
	{0x4410'8a11U, 0xaf93'eea6U}, {0x4411'89c8U, 0x5c96'e511U},
	{0x4412'8874U, 0x3778'1d53U}, {0x4414'9219U, 0xb1c4'aad7U},
	{0x4414'a1feU, 0x19e2'f423U}, {0x4438'f2adU, 0x77eb'7780U},
	{0x4443'972cU, 0xa290'8376U}, {0x4446'845eU, 0x6ce4'1e97U},
	{0x4447'82a7U, 0xea78'9ef6U}, {0x4452'6668U, 0x1439'e930U},
	{0x4455'8882U, 0x686f'8a9cU}, {0x4456'97cfU, 0x6733'e2d0U},
	{0x445c'8257U, 0xe055'f256U}, {0x445e'8259U, 0x5401'b1f4U},
	{0x445f'7531U, 0x4c46'65b5U}, {0x4460'13aeU, 0x1887'880fU},
	{0x4465'fb56U, 0xa492'7e32U}, {0x4468'f6f4U, 0xef3e'0291U},
	{0x4480'b92aU, 0x521a'786aU}, {0x4481'a21eU, 0x58d3'eaf0U},
	{0x4483'4009U, 0x8061'a980U}, {0x4484'a9d3U, 0x4fa2'56f3U},
	{0x4485'02efU, 0x3a12'6629U}, {0x4485'b545U, 0xb86e'46d2U},
	{0x4487'1110U, 0xae64'6114U}, {0x448c'788cU, 0xc8bc'aa21U},
	{0x448d'83b7U, 0x6f45'bb64U}, {0x4491'0c30U, 0xd684'c3c9U},
	{0x4491'ae66U, 0x77ec'd6efU}, {0x4493'5d46U, 0x6aed'9465U},
	{0x4495'a30fU, 0x68cb'd373U}, {0x4497'9a60U, 0x76f4'0fb2U},
	{0x4497'be02U, 0x41a3'21adU}, {0x449a'9d53U, 0xc83d'd8f1U},
	{0x449b'05edU, 0x83cb'd2eeU}, {0x449b'2707U, 0x6479'e94aU},
	{0x449b'5100U, 0x64db'6cd9U}, {0x449d'8f52U, 0xd0e6'80a1U},
	{0x449f'8e3dU, 0x1ff7'd204U}, {0x44a1'a24fU, 0x9a81'ead6U},
	{0x44a2'bdfbU, 0x42f7'03d3U}, {0x44a3'0748U, 0xed8a'c4a3U},
	{0x44a5'91d9U, 0xbd42'cb37U}, {0x44a7'8e2fU, 0x8f47'be78U},
	{0x44a8'1fa5U, 0xd091'1ff7U}, {0x44ab'7417U, 0x9798'2de4U},
	{0x44ac'0015U, 0x182e'4a7fU}, {0x44af'd659U, 0x8c36'554aU},
	{0x44b1'1a4bU, 0x409d'5923U}, {0x44b7'1748U, 0x3f54'c794U},
	{0x44be'c32aU, 0x2d24'6a69U}, {0x44c4'390cU, 0xc3ca'9ab3U},
	{0x44c8'8f4eU, 0xa862'cb61U}, {0x44c8'b007U, 0x38dc'4474U},
	{0x44ca'8204U, 0x5b41'acbaU}, {0x44cb'4935U, 0xcb26'f4a6U},
	{0x44cb'8965U, 0x43f1'f4b0U}, {0x44ce'8e2eU, 0x3f9c'4e96U},
	{0x44cf'7340U, 0x6053'375fU}, {0x44cf'93ffU, 0xe7b6'bcc4U},
	{0x44d3'9074U, 0x0ace'd691U}, {0x44d6'b959U, 0x7052'24bbU},
	{0x44d8'831aU, 0x81c9'815eU}, {0x44d9'8856U, 0x0ea2'0ef8U},
	{0x44db'8c7dU, 0x25c7'ea76U}, {0x44df'0ab3U, 0x98be'571cU},
	{0x44df'68e0U, 0xf22b'5681U}, {0x44e3'0c35U, 0x6395'b2deU},
	{0x44e6'e52fU, 0xd29f'c2fbU}, {0x44e8'6989U, 0x0a8a'29e1U},
	{0x44f1'09f2U, 0xfeab'dc12U}, {0x44fa'4f61U, 0x19c5'70cfU},
	{0x44fd'2909U, 0x0a52'a67dU}, {0x44fe'3948U, 0xf06f'1af0U},
	{0x4500'dfafU, 0x07bc'59bcU}, {0x4500'fab7U, 0x4c1f'50dcU},
	{0x450b'fe70U, 0x1724'9f89U}, {0x450c'a32bU, 0x4bed'8a8eU},
	{0x450d'e523U, 0x8cd2'7a94U}, {0x4511'b033U, 0x58d7'618bU},
	{0x4515'b768U, 0xd8c6'63feU}, {0x4516'9b7aU, 0xad7a'5301U},
	{0x4518'b93aU, 0x0549'7301U}, {0x4522'9c67U, 0xc96c'7e28U},
	{0x4528'44e2U, 0x76ae'ec5aU}, {0x4528'a1edU, 0x122c'8f50U},
	{0x452e'25e2U, 0x52bd'e8d1U}, {0x4530'1d0bU, 0x8e3f'8501U},
	{0x4530'5663U, 0x8111'3912U}, {0x4538'2882U, 0xcffe'fe72U},
	{0x4543'8c48U, 0x217b'8f51U}, {0x4547'cd0cU, 0xaa79'44f3U},
	{0x4547'd47fU, 0x9b62'3954U}, {0x4547'ea69U, 0x2527'baf9U},
	{0x4548'3c33U, 0xe9be'5feaU}, {0x4548'6714U, 0xc5b8'774aU},
	{0x454b'1ae6U, 0x5f65'8dcbU}, {0x4556'c3fbU, 0x0414'4885U},
	{0x455d'edf9U, 0x5fff'17c8U}, {0x4560'4fa4U, 0x1f2c'a443U},
	{0x4561'3bf1U, 0x57fa'e0c8U}, {0x4561'786dU, 0xc3e5'99feU},
	{0x4564'0cabU, 0x7b09'92b1U}, {0x4566'7414U, 0xe9e9'7261U},
	{0x456d'01e3U, 0x5873'2f96U}, {0x4573'160bU, 0x7ebf'47d9U},
	{0x457f'3314U, 0x26be'6c7eU}, {0x4580'7fbaU, 0x2923'8c09U},
	{0x4583'3210U, 0x5ffa'9ccfU}, {0x4585'574dU, 0x4ec5'a8ccU},
	{0x458c'7279U, 0x71f4'030eU}, {0x458f'81dbU, 0xa173'564bU},
	{0x4596'0f04U, 0xaf7b'2e9fU}, {0x459d'984dU, 0x166e'a869U},
	{0x45a9'66faU, 0x40ed'ba58U}, {0x45ad'687aU, 0x379e'6815U},
	{0x45c1'e2c1U, 0xf26a'eb13U}, {0x45c4'973bU, 0xea4f'913cU},
	{0x45c6'8b71U, 0x7901'e0e6U}, {0x45c8'49ebU, 0xdb49'914eU},
	{0x45c8'5db8U, 0xe511'e3ceU}, {0x45ca'6bf1U, 0x6b4e'c76bU},
	{0x45ce'02a4U, 0x4bb4'a74eU}, {0x45d3'f05fU, 0xad9f'9382U},
	{0x45d4'42abU, 0x2a40'7f32U}, {0x45d6'98cbU, 0xd9a7'715dU},
	{0x45d8'1502U, 0xac8f'572dU}, {0x45d9'f48dU, 0xe1e5'2f80U},
	{0x45fe'cdf6U, 0x8a36'cd1aU}, {0x6455'8fafU, 0xf1c1'dbbfU},
	{0x6456'80f9U, 0xb651'c417U}, {0x646b'03c0U, 0x007a'8b3dU},
	{0x6488'a6d4U, 0xbcc9'96efU}, {0x6489'b25bU, 0x5e8e'be75U},
	{0x6494'85eeU, 0x824d'b1eeU}, {0x6497'910eU, 0x2aa0'578cU},
	{0x64ad'2100U, 0x0afe'42e9U}, {0x64af'6cebU, 0x2904'dccdU},
	{0x64bb'8508U, 0x93fa'fc8cU}, {0x64c0'9c0dU, 0xd38e'99bcU},
	{0x64ca'b40eU, 0xe701'1e09U}, {0x64cb'a7c6U, 0xfb3f'fee6U},
	{0x64d0'9369U, 0x1b7b'5d9eU}, {0x64db'49b5U, 0x30d3'868eU},
	{0x64f8'19d4U, 0x3ad9'bbefU}, {0x6540'22feU, 0xa73b'6cfbU},
	{0x6540'875eU, 0x4ba4'8bc5U}, {0x6541'9e3fU, 0x11de'8739U},
	{0x6542'afaaU, 0x3e72'a9c4U}, {0x6543'8c4dU, 0xc92b'a212U},
	{0x6544'37a2U, 0x4502'6976U}, {0x6545'9930U, 0x1fef'4cefU},
	{0x6547'2830U, 0xd769'1735U}, {0x654d'a882U, 0xaa78'113eU},
	{0x6550'30a3U, 0x545d'abb4U}, {0x6551'31b8U, 0x8af7'7f55U},
	{0x6551'3fe8U, 0x8c14'4f21U}, {0x6553'be3fU, 0x19b3'f207U},
	{0x6554'bde2U, 0xb940'e0baU}, {0x6555'709eU, 0xf323'f51dU},
	{0x6556'0183U, 0x3e27'6106U}, {0x6557'a26fU, 0x857a'74c7U},
	{0x655a'b8cfU, 0x3eda'a287U}, {0x655c'9004U, 0xd334'6238U},
	{0x655d'981eU, 0xdeaf'0817U}, {0x655d'ad1fU, 0xe535'c388U},
	{0x655f'b0a9U, 0x2692'4a84U}, {0x6580'a153U, 0x834c'926eU},
	{0x6581'b81fU, 0x1ba9'c4b8U}, {0x6581'fc12U, 0x4c3e'6912U},
	{0x6582'8661U, 0xde77'fd10U}, {0x6583'b856U, 0x3e00'531cU},
	{0x6586'af6eU, 0x59ba'8b22U}, {0x6587'b855U, 0x8d60'54c6U},
	{0x6588'ae10U, 0xec47'8673U}, {0x6588'd022U, 0x3796'5182U},
	{0x6589'9269U, 0x6798'1121U}, {0x6589'b6c1U, 0x4b94'1b49U},
	{0x658a'9288U, 0x3d77'9522U}, {0x658e'19e7U, 0x902c'1909U},
	{0x658e'31ffU, 0x2e05'9e6eU}, {0x658f'c476U, 0x717a'76bdU},
	{0x6590'25d3U, 0x09e8'67b5U}, {0x6592'04f5U, 0x3954'fb48U},
	{0x6592'1d62U, 0x1e0c'5a19U}, {0x6594'b816U, 0xdcb2'ff5bU},
	{0x6595'7246U, 0xbc26'a458U}, {0x6598'2686U, 0xb706'ce78U},
	{0x6598'8038U, 0x6c81'f733U}, {0x6599'9c34U, 0x540c'20afU},
	{0x659b'8423U, 0x3a36'1b76U}, {0x659d'bd41U, 0x0edf'2924U},
	{0x659e'9c10U, 0x9d79'1631U}, {0x65c0'4581U, 0x21b2'faaaU},
	{0x65c4'9723U, 0xf45c'e4e6U}, {0x65c4'be0fU, 0x4c2c'5882U},
	{0x65c5'3da2U, 0x96f1'9eb3U}, {0x65c6'3ce4U, 0x9f37'1a31U},
	{0x65c6'812cU, 0xde22'870fU}, {0x65c7'8402U, 0x7932'0914U},
	{0x65c8'9999U, 0xc254'eb17U}, {0x65c8'a516U, 0x4299'2170U},
	{0x65c9'b95dU, 0xb532'02ccU}, {0x65ca'a413U, 0x5875'd2d9U},
	{0x65cb'ae2fU, 0x3500'8b43U}, {0x65cc'801dU, 0xdb17'fc10U},
	{0x65cc'bb21U, 0xbc34'0a5bU}, {0x65cd'8203U, 0xfcf5'0d2eU},
	{0x65cf'33cfU, 0x6943'8570U}, {0x65d0'b0f0U, 0x3e9d'4918U},
	{0x65d2'3d6cU, 0x5936'2fbcU}, {0x65d3'26c0U, 0xea92'5b77U},
	{0x65d5'a673U, 0x85ca'2faaU}, {0x65d7'bde9U, 0x43de'8635U},
	{0x65d9'aedaU, 0xd843'bcd8U}, {0x65da'5958U, 0x1026'236aU},
	{0x65da'9c1dU, 0xbe5c'1837U}, {0x65dd'b62aU, 0x4038'622dU},
	{0x65de'0957U, 0x3416'63bcU}, {0x65df'801eU, 0x571b'a8a8U},
	{0x65df'adb6U, 0x71e7'4b1aU}, {0x65e5'6fa9U, 0xaf6b'42bbU},
	{0x8408'f466U, 0xf9e3'15caU}, {0x843b'61ebU, 0x7723'1072U},
	{0x8497'9d40U, 0xee11'f691U}, {0x84ad'd993U, 0x3653'eaa2U},
	{0x84d2'0bd8U, 0xd35c'a47cU}, {0x84e0'10d0U, 0x9005'aa00U},
	{0x84fb'dbedU, 0x837d'0decU}, {0x8515'c42dU, 0xb1bb'f2edU},
	{0x85f1'0feaU, 0x1dc2'eb13U}, {0xa409'46e0U, 0x705b'5de5U},
	{0xa420'a160U, 0x795c'ba7fU}, {0xa429'42e0U, 0xe508'c7dbU},
	{0xa441'a153U, 0x121c'4b2dU}, {0xa44a'4161U, 0x90fc'34bbU},
	{0xa488'3716U, 0x1f4e'ecdcU}, {0xa520'e941U, 0x5e2b'afdbU},
	{0xa521'e943U, 0xa9e9'baf2U}, {0xa52c'bd03U, 0xedcc'2e06U},
	{0xa54a'4180U, 0x4e01'7a9aU}, {0xa56b'c32bU, 0x31cc'd5b7U},
	{0xa590'1a81U, 0x0420'f92aU}, {0xa5a0'e2a0U, 0xba5c'd642U},
	{0xa5a1'e2a2U, 0xc36c'7a50U}, {0xa5b2'553fU, 0x97b5'91eaU},
	{0xa5e2'e346U, 0x7482'bd2fU}, {0xc40f'df20U, 0x6ab6'17d3U},
	{0xc473'24acU, 0xb3df'73c0U}, {0xc47a'f206U, 0xf484'92d8U},
	{0xc4b0'5157U, 0xc75c'c0a5U}, {0xc4bd'9e4cU, 0x0110'250aU},
	{0xc4eb'8c46U, 0xacd2'1802U}, {0xc551'c648U, 0x17b0'f074U},
	{0xc558'4138U, 0xffcf'ad9eU}, {0xc582'e061U, 0xcdc3'6d56U},
	{0xe406'3a59U, 0x0d09'1fa2U}, {0xe409'46c0U, 0xd4de'6510U},
	{0xe429'42c0U, 0xfe69'2299U}, {0xe445'e53dU, 0xa8e8'0cbeU},
	{0xe449'2707U, 0x8cd1'9317U}, {0xe450'c046U, 0x7277'fd76U},
	{0xe48e'ae94U, 0x7179'2c56U}, {0xe4e2'afe0U, 0xc85f'edccU},
	{0xe4e6'4140U, 0xba1e'f8cbU}, {0xe4fd'924dU, 0x62a7'9b09U},
	{0xe508'7a3dU, 0x121f'5011U}, {0xe511'820bU, 0xb3d3'cc42U},
	{0xe517'f4d1U, 0x5441'd970U}, {0xe5b0'aeafU, 0x265a'137dU},
	{0xe5b0'e000U, 0x2be0'62b7U}, {0xe5b1'e002U, 0x1f98'dcadU},
	{0xe5b5'931dU, 0xc63b'7fa7U}, {0xe5da'bbffU, 0x4adc'8914U},
	{0xe5df'f9c6U, 0x57b9'7976U}, {0xe5eb'42a0U, 0x2aea'5b5fU},
	{0xe5f4'62c6U, 0x4d87'5547U},
};
// clang-format on

[[nodiscard]] bool same_registers(const CpuState &left, const CpuState &right)
{
	return std::memcmp(left.vectors.data(), right.vectors.data(),
		       sizeof(left.vectors)) == 0 &&
		left.sve_predicates == right.sve_predicates &&
		left.registers == right.registers && left.sp == right.sp &&
		left.nzcv == right.nzcv && left.fpsr == right.fpsr &&
		left.fpcr == right.fpcr && left.pc == right.pc;
}

void words_compute_what_the_architecture_says()
{
	for (const auto &[word, digest] : expected) {
		require(detail::sm0_vector_word(word) &&
			!detail::sm0_family_word(word));
		Digest actual;
		for (unsigned number = 0; number < states_per_word; ++number) {
			CpuState cpu;
			Region memory;
			prepare(cpu, memory, word, number);
			const CpuState before = cpu;
			const std::uint64_t contents = memory.digest();
			const auto result = detail::execute_sm0_vector(cpu, word, memory);
			require(result.event != detail::Sm0Event::fatal);
			const bool faulted =
				result.event == detail::Sm0Event::memory_fault;
			const bool store = detail::sm0_vector_store(word);
			if (faulted) {
				require(same_registers(cpu, before) &&
					memory.digest() == contents);
				require(result.access ==
					(store ? MemoryAccess::write : MemoryAccess::read));
			}
			require(store || memory.bytes_stored == 0U);
			require(cpu.pc == before.pc);
			actual.add(cpu, memory.digest(), faulted, result.fault_address);
		}
		if (actual.value() != digest) {
			std::fprintf(stderr, "%08x: digest %08x, expected %08x\n", word,
				actual.value(), digest);
			require(false);
		}
	}
}

/* Executes `word`, which must not fault. */
void run(CpuState &cpu, std::uint32_t word)
{
	Region memory;
	require(detail::execute_sm0_vector(cpu, word, memory).event ==
		detail::Sm0Event::retired);
}

void fill(CpuState &cpu, unsigned index, std::uint8_t first,
	std::uint8_t step = 0)
{
	for (unsigned at = 0; at < 16U; ++at)
		cpu.vectors[index].bytes[at] =
			static_cast<std::byte>(first + at * step);
}

[[nodiscard]] std::uint32_t word_at(const CpuState &cpu, unsigned index,
	unsigned at)
{
	std::uint32_t value = 0;
	std::memcpy(&value, cpu.vectors[index].bytes.data() + at * 4U,
		sizeof(value));
	return value;
}

constexpr std::uint32_t n_flag = 1U << 31U;
constexpr std::uint32_t z_flag = 1U << 30U;
constexpr std::uint32_t c_flag = 1U << 29U;

void inactive_elements_keep_or_clear()
{
	CpuState cpu;
	fill(cpu, 0, 0x11);
	fill(cpu, 1, 0x01);
	/* Only the lowest bit of an element's predicate counts. */
	cpu.sve_predicates[0] = 0xeef1U;
	run(cpu, 0x0480'0020U); /* ADD Z0.S, P0/M, Z0.S, Z1.S */
	require(word_at(cpu, 0, 0) == 0x1212'1212U &&
		word_at(cpu, 0, 1) == 0x1212'1212U &&
		word_at(cpu, 0, 2) == 0x1111'1111U &&
		word_at(cpu, 0, 3) == 0x1111'1111U);
	run(cpu, 0x0490'2020U); /* MOVPRFX Z0.S, P0/Z, Z1.S */
	require(word_at(cpu, 0, 1) == 0x0101'0101U &&
		word_at(cpu, 0, 2) == 0U && word_at(cpu, 0, 3) == 0U);
	fill(cpu, 0, 0x11);
	run(cpu, 0x0491'2020U); /* MOVPRFX Z0.S, P0/M, Z1.S */
	require(word_at(cpu, 0, 0) == 0x0101'0101U &&
		word_at(cpu, 0, 3) == 0x1111'1111U);
	/* A reduction clears the rest of V_d. */
	fill(cpu, 0, 0xff);
	run(cpu, 0x0481'2020U); /* UADDV D0, P0, Z1.S */
	require(word_at(cpu, 0, 0) == 0x0202'0202U && word_at(cpu, 0, 1) == 0U &&
		word_at(cpu, 0, 2) == 0U && word_at(cpu, 0, 3) == 0U);
}

void predicates_set_the_flags()
{
	CpuState cpu;
	run(cpu, 0x2518'e3e0U); /* PTRUE P0.B */
	require(cpu.sve_predicates[0] == 0xffffU && cpu.nzcv == 0U);
	run(cpu, 0x2599'e3e0U); /* PTRUES P0.S */
	require(cpu.sve_predicates[0] == 0x1111U && cpu.nzcv == n_flag);
	/* WHILELS P0.S, XZR, X8: X8 + 1 elements, at most all. */
	cpu.registers[8] = 1;
	run(cpu, 0x25a8'1ff0U);
	require(cpu.sve_predicates[0] == 0x0011U &&
		cpu.nzcv == (n_flag | c_flag));
	cpu.registers[8] = ~std::uint64_t{0};
	run(cpu, 0x25a8'1ff0U);
	require(cpu.sve_predicates[0] == 0x1111U && cpu.nzcv == n_flag);
	/* PTEST P1, P0.B without an active element. */
	cpu.sve_predicates[1] = 0;
	run(cpu, 0x2550'c400U);
	require(cpu.nzcv == (z_flag | c_flag));
}

/* WHILEWR and WHILERW with addresses less than an element apart: the
 * distance is zero elements, and every element is active. */
void overlapping_within_an_element_is_no_overlap()
{
	CpuState cpu;
	for (const std::uint32_t word :
	     {0x25a1'3000U /* WHILEWR P0.S, X0, X1 */,
	      0x25a1'3010U /* WHILERW P0.S, X0, X1 */}) {
		cpu.registers[0] = 0x1000;
		for (const std::uint64_t distance : {0U, 1U, 3U}) {
			cpu.registers[1] = 0x1000U + distance;
			run(cpu, word);
			require(cpu.sve_predicates[0] == 0x1111U && cpu.nzcv == n_flag);
		}
		cpu.registers[1] = 0x1008;
		run(cpu, word);
		require(cpu.sve_predicates[0] == 0x0011U &&
			cpu.nzcv == (n_flag | c_flag));
		cpu.registers[1] = 0x0ff8;
		run(cpu, word);
		require(cpu.sve_predicates[0] ==
			((word & 0x10U) != 0U ? 0x0011U : 0x1111U));
	}
}

void accesses_are_all_or_nothing()
{
	constexpr std::uint32_t ld1b = 0xa400'a020U; /* LD1B Z0.B, P0/Z, [X1] */
	constexpr std::uint32_t st1b = 0xe400'e020U; /* ST1B Z0.B, P0, [X1] */
	CpuState cpu;
	Region memory;
	memory.fill(1);
	fill(cpu, 0, 1, 1);
	cpu.registers[1] = region + region_size - 8U;
	const std::uint64_t contents = memory.digest();
	for (const std::uint32_t word : {ld1b, st1b}) {
		cpu.sve_predicates[0] = 0xffff;
		const CpuState before = cpu;
		const auto result = detail::execute_sm0_vector(cpu, word, memory);
		require(result.event == detail::Sm0Event::memory_fault &&
			!result.alignment &&
			result.fault_address == region + region_size &&
			same_registers(cpu, before));
		require(memory.digest() == contents && memory.bytes_stored == 0U);
	}
	/* Inactive elements access nothing. */
	cpu.sve_predicates[0] = 0x00ff;
	require(detail::execute_sm0_vector(cpu, st1b, memory).event ==
		detail::Sm0Event::retired);
	require(memory.bytes_stored == 8U);
	fill(cpu, 0, 0xff);
	require(detail::execute_sm0_vector(cpu, ld1b, memory).event ==
		detail::Sm0Event::retired);
	require(word_at(cpu, 0, 0) == 0x0403'0201U &&
		word_at(cpu, 0, 1) == 0x0807'0605U && word_at(cpu, 0, 2) == 0U &&
		word_at(cpu, 0, 3) == 0U);
	/* No active element, no access and no check of the base. */
	cpu.sve_predicates[0] = 0;
	cpu.registers[1] = 0;
	require(detail::execute_sm0_vector(cpu, ld1b, memory).event ==
		detail::Sm0Event::retired);
	require(word_at(cpu, 0, 0) == 0U);
	/* A misaligned SP. */
	cpu.sve_predicates[0] = 1;
	cpu.sp = region + 8U;
	const auto result =
		detail::execute_sm0_vector(cpu, 0xa400'a3e0U, memory);
	require(result.event == detail::Sm0Event::memory_fault &&
		result.alignment && result.fault_address == region + 8U);
}

void other_words_are_refused()
{
	constexpr std::array<std::uint32_t, 26> refused{
		0xa400'6020U, /* LDFF1B Z0.B, P0/Z, [X1, X0] */
		0xa410'a020U, /* LDNF1B Z0.B, P0/Z, [X1] */
		0x2519'f000U, /* RDFFR P0.B */
		0x2528'9000U, /* WRFFR P0.B */
		0x252c'9000U, /* SETFFR */
		0x0420'b800U, /* FEXPA with a reserved size */
		0x0460'b800U, /* FEXPA Z0.H, Z0.H */
		0x0460'b000U, /* FTSSEL Z0.H, Z0.H, Z0.H */
		0x05a0'0000U, /* ZIP1 Z0.Q, Z0.Q, Z0.Q */
		0x6460'8000U, /* BFDOT Z0.S, Z0.H, Z0.H */
		0x658a'a000U, /* BFCVT Z0.H, P0/M, Z0.S */
		0x4522'e000U, /* AESE Z0.B, Z0.B, Z0.B */
		0x4520'f400U, /* RAX1 Z0.D, Z0.D, Z0.D */
		0x0414'0000U, /* SDIV of bytes */
		0x0454'0000U, /* SDIV of halfwords */
		0x04c0'2000U, /* SADDV of doublewords */
		0x0500'0000U | (0x1fffU << 5U), /* ORR of a reserved mask */
		0x2538'e000U, /* DUP Z0.B, #0, LSL #8 */
		0xa41f'4000U, /* LD1B with XZR as the index */
		0x0420'e3e0U, /* CNTB X0, of the vector-length family */
		0x8580'4000U, /* LDR Z0, [X0], a spill word */
		0xe580'0000U, /* STR P0, [X0], a spill word */
		0xc000'0000U, /* ADDHA, of SME */
		0x4e20'8400U, /* ADD V0.16B, V0.16B, V0.16B */
		0xd503'201fU, /* NOP */
		0x0000'0000U, /* UDF */
	};
	for (const auto word : refused) {
		if (detail::sm0_vector_word(word))
			std::fprintf(stderr, "%08x is accepted\n", word);
		require(!detail::sm0_vector_word(word));
		CpuState cpu;
		Region memory;
		prepare(cpu, memory, word, 1);
		const CpuState before = cpu;
		const std::uint64_t contents = memory.digest();
		require(detail::execute_sm0_vector(cpu, word, memory).event ==
			detail::Sm0Event::fatal);
		require(same_registers(cpu, before) && memory.digest() == contents);
	}
}

} // namespace

int main()
{
	words_compute_what_the_architecture_says();
	inactive_elements_keep_or_clear();
	predicates_set_the_flags();
	overlapping_within_an_element_is_no_overlap();
	accesses_are_all_or_nothing();
	other_words_are_refused();
	return 0;
}
