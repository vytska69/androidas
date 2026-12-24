// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/detail/sm0_vector.hpp"

#include "cpu/arm64/sve_profile.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

/*
 * TEMPORARY: replace this whole file. It holds just enough of the interface
 * to run the engines' wiring: PTRUE and PTRUES, ADD (vectors, unpredicated) and the
 * contiguous LD1B and ST1B of byte elements (scalar plus immediate).
 */

namespace uml::cpu::arm64::detail {
namespace {

constexpr std::size_t vector_bytes = 16;

[[nodiscard]] constexpr bool ptrue_word(std::uint32_t word) noexcept
{
	return (word & 0xff3e'fc10U) == 0x2518'e000U;
}

[[nodiscard]] constexpr bool add_word(std::uint32_t word) noexcept
{
	return (word & 0xff20'fc00U) == 0x0420'0000U;
}

[[nodiscard]] constexpr bool ld1b_word(std::uint32_t word) noexcept
{
	return (word & 0xfff0'e000U) == 0xa400'a000U;
}

[[nodiscard]] constexpr bool st1b_word(std::uint32_t word) noexcept
{
	return (word & 0xfff0'e000U) == 0xe400'e000U;
}

void execute_ptrue(CpuState &cpu, std::uint32_t word) noexcept
{
	const auto element = std::size_t{1} << ((word >> 22) & 3U);
	const auto active = predicate_pattern_count((word >> 5) & 31U,
		static_cast<unsigned>(vector_bytes / element));
	std::uint16_t predicate = 0;
	for (std::size_t index = 0; index < active; ++index)
		predicate = static_cast<std::uint16_t>(
			predicate | (1U << (index * element)));
	cpu.sve_predicates[word & 15U] = predicate;
	/* PTRUES: N is the first element, Z none, C not the last. */
	if ((word & 0x1'0000U) != 0U)
		cpu.nzcv = ((predicate & 1U) != 0U ? 0x8000'0000U : 0U) |
			(predicate == 0U ? 0x4000'0000U : 0U) |
			(((predicate >> (vector_bytes - element)) & 1U) == 0U ?
				0x2000'0000U : 0U);
}

void execute_add(CpuState &cpu, std::uint32_t word) noexcept
{
	const auto element = std::size_t{1} << ((word >> 22) & 3U);
	const auto &left = cpu.vectors[(word >> 5) & 31U].bytes;
	const auto &right = cpu.vectors[(word >> 16) & 31U].bytes;
	std::array<std::byte, vector_bytes> result{};
	for (std::size_t at = 0; at < vector_bytes; at += element) {
		std::uint64_t first = 0;
		std::uint64_t second = 0;
		std::memcpy(&first, left.data() + at, element);
		std::memcpy(&second, right.data() + at, element);
		first += second;
		std::memcpy(result.data() + at, &first, element);
	}
	std::memcpy(cpu.vectors[word & 31U].bytes.data(), result.data(),
		vector_bytes);
}

[[nodiscard]] Sm0Result execute_contiguous(CpuState &cpu, std::uint32_t word,
	Sm0Memory &memory, bool store) noexcept
{
	const auto access = store ? ::uml::memory::MemoryAccess::write
				  : ::uml::memory::MemoryAccess::read;
	const auto base_register = (word >> 5) & 31U;
	const auto base = cpu.read_register(base_register, true);
	const auto predicate = cpu.sve_predicates[(word >> 10) & 7U];
	const auto offset =
		static_cast<std::int64_t>(((word >> 16) & 15U) ^ 8U) - 8;
	const auto start = base + static_cast<std::uint64_t>(offset) *
		vector_bytes;
	if (predicate != 0U && base_register == 31U && (base & 15U) != 0U)
		return {.event = Sm0Event::memory_fault, .alignment = true,
			.access = access, .fault_address = base};
	std::array<std::byte *, vector_bytes> hosts{};
	for (std::size_t lane = 0; lane < vector_bytes; ++lane) {
		if (((predicate >> lane) & 1U) == 0U)
			continue;
		const auto address = cpu.untag_data_address(start + lane);
		hosts[lane] = memory.translate(address, access);
		if (hosts[lane] == nullptr)
			return {.event = Sm0Event::memory_fault,
				.access = access, .fault_address = address};
	}
	auto &vector = cpu.vectors[word & 31U].bytes;
	for (std::size_t lane = 0; lane < vector_bytes; ++lane) {
		if (store) {
			if (hosts[lane] != nullptr) {
				*hosts[lane] = vector[lane];
				memory.stored(hosts[lane], 1);
			}
		} else {
			vector[lane] = hosts[lane] != nullptr ? *hosts[lane]
							      : std::byte{};
		}
	}
	return {};
}

} // namespace

bool sm0_vector_word(std::uint32_t word) noexcept
{
	return ptrue_word(word) || add_word(word) || ld1b_word(word) ||
		st1b_word(word);
}

Sm0Result execute_sm0_vector(CpuState &cpu, std::uint32_t word,
	Sm0Memory &memory) noexcept
{
	cpu.access_fp_state();
	if (ptrue_word(word)) {
		execute_ptrue(cpu, word);
		return {};
	}
	if (add_word(word)) {
		execute_add(cpu, word);
		return {};
	}
	if (ld1b_word(word) || st1b_word(word))
		return execute_contiguous(cpu, word, memory, st1b_word(word));
	return {.event = Sm0Event::fatal};
}

} // namespace uml::cpu::arm64::detail
