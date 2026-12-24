// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/detail/sm0_spill.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

/*
 * What the handlers of the SVE words outside streaming mode (sm0_vector.cpp
 * and sm0_vector_float.hpp) share: the 16-byte vector as typed elements, the
 * register file, the predicates and their flags, and the loops that apply an
 * element operation. An element operation takes and returns its elements
 * zero-extended to 64 bits, with the element's width in bits; what it returns
 * above that width is dropped.
 */

namespace uml::cpu::arm64::detail::sm0 {

using u8 = std::uint8_t;
using u16 = std::uint16_t;
using u32 = std::uint32_t;
using u64 = std::uint64_t;
using i64 = std::int64_t;
__extension__ using i128 = __int128;
__extension__ using u128 = unsigned __int128;

inline constexpr unsigned vector_size = 16U;

struct Vector final {
	alignas(16) std::array<std::byte, vector_size> bytes{};

	template<typename T>
	[[nodiscard]] T get(unsigned element) const noexcept
	{
		T value;
		std::memcpy(&value, bytes.data() + element * sizeof(T),
			sizeof(T));
		return value;
	}

	template<typename T>
	void set(unsigned element, T value) noexcept
	{
		std::memcpy(bytes.data() + element * sizeof(T), &value,
			sizeof(T));
	}

	/* The element of `size` (log2 of its bytes), zero-extended. */
	[[nodiscard]] u64 element(unsigned index, unsigned size) const noexcept
	{
		switch (size) {
		case 0: return get<u8>(index);
		case 1: return get<u16>(index);
		case 2: return get<u32>(index);
		default: return get<u64>(index);
		}
	}

	void set_element(unsigned index, unsigned size, u64 value) noexcept
	{
		switch (size) {
		case 0: set(index, static_cast<u8>(value)); break;
		case 1: set(index, static_cast<u16>(value)); break;
		case 2: set(index, static_cast<u32>(value)); break;
		default: set(index, value); break;
		}
	}
};

template<typename T>
inline constexpr unsigned elements = vector_size / sizeof(T);
template<typename T>
inline constexpr unsigned width = sizeof(T) * 8U;

[[nodiscard]] constexpr unsigned bits(u32 word, unsigned low,
	unsigned count) noexcept
{
	return (word >> low) & ((1U << count) - 1U);
}
[[nodiscard]] constexpr bool bit(u32 word, unsigned position) noexcept
{
	return ((word >> position) & 1U) != 0U;
}
[[nodiscard]] constexpr unsigned rd(u32 word) noexcept
{
	return word & 31U;
}
[[nodiscard]] constexpr unsigned rn(u32 word) noexcept
{
	return bits(word, 5, 5);
}
[[nodiscard]] constexpr unsigned rm(u32 word) noexcept
{
	return bits(word, 16, 5);
}
/* The governing predicate P0 to P7 of the predicated forms. */
[[nodiscard]] constexpr unsigned pg(u32 word) noexcept
{
	return bits(word, 10, 3);
}
[[nodiscard]] constexpr unsigned size_of(u32 word) noexcept
{
	return bits(word, 22, 2);
}

[[nodiscard]] constexpr u64 mask(unsigned count) noexcept
{
	return count >= 64U ? ~u64{0} : (u64{1} << count) - 1U;
}
/* The low `count` bits of `value` as a signed number. */
[[nodiscard]] constexpr i64 sx(u64 value, unsigned count) noexcept
{
	return static_cast<i64>(value << (64U - count)) >> (64U - count);
}

struct Machine final {
	CpuState &cpu;
	Sm0Memory &memory;
	Sm0Result result{};

	[[nodiscard]] Vector z(unsigned index) const noexcept
	{
		Vector value;
		std::memcpy(value.bytes.data(),
			cpu.vectors[index & 31U].bytes.data(), vector_size);
		return value;
	}
	void set_z(unsigned index, const Vector &value) noexcept
	{
		std::memcpy(cpu.vectors[index & 31U].bytes.data(),
			value.bytes.data(), vector_size);
	}
	[[nodiscard]] u32 p(unsigned index) const noexcept
	{
		return cpu.sve_predicates[index & 15U];
	}
	void set_p(unsigned index, u32 value) noexcept
	{
		cpu.sve_predicates[index & 15U] = static_cast<u16>(value);
	}
	[[nodiscard]] u64 x(unsigned index) const noexcept
	{
		return cpu.read_register(index, false);
	}
	void set_x(unsigned index, u64 value) noexcept
	{
		cpu.write_register(index, value, false);
	}
};

/* A handler executes one word, whose form the table has decided. */
using Handler = void (*)(Machine &, u32) noexcept;

/* Whether the element of `size` at `index` is active in `predicate`: the bit
 * of its lowest byte decides. */
[[nodiscard]] constexpr bool active(u32 predicate, unsigned index,
	unsigned size) noexcept
{
	return ((predicate >> (index << size)) & 1U) != 0U;
}

/* The predicate bits that decide elements of `size`. */
[[nodiscard]] constexpr u32 element_bits(unsigned size) noexcept
{
	constexpr std::array<u32, 5> every{
		0xffffU, 0x5555U, 0x1111U, 0x0101U, 0x0001U};
	return every[size];
}

/* PredTest(): the flags of `value` under `governing`. */
inline void set_flags(Machine &m, u32 governing, u32 value,
	unsigned size) noexcept
{
	governing &= element_bits(size);
	const u32 taken = governing & value;
	const u32 first = governing & (~governing + 1U);
	const u32 last = governing == 0U ? 0U :
		u32{1} << (31U - static_cast<unsigned>(
			__builtin_clz(governing)));
	const bool n = (taken & first) != 0U;
	const bool z = taken == 0U;
	const bool c = (taken & last) == 0U;
	m.cpu.nzcv = (n ? 1U << 31 : 0U) | (z ? 1U << 30 : 0U) |
		(c ? 1U << 29 : 0U);
}

/* The number of the last active element of `size`, or -1. */
[[nodiscard]] constexpr int last_active(u32 predicate, unsigned size) noexcept
{
	predicate &= element_bits(size);
	return predicate == 0U ? -1 :
		(31 - __builtin_clz(predicate)) >> size;
}

/* Calls function.template operator()<T>() with the unsigned element type of
 * `size`. */
template<typename Function>
decltype(auto) by_size(unsigned size, Function &&function) noexcept
{
	switch (size) {
	case 0: return function.template operator()<u8>();
	case 1: return function.template operator()<u16>();
	case 2: return function.template operator()<u32>();
	default: return function.template operator()<u64>();
	}
}

using Unary = u64 (*)(u64 n, unsigned width);
using Binary = u64 (*)(u64 n, u64 m, unsigned width);
using Ternary = u64 (*)(u64 d, u64 n, u64 m, unsigned width);

template<Unary operation>
[[nodiscard]] Vector map(const Vector &n, unsigned size) noexcept
{
	return by_size(size, [&]<typename T>() noexcept {
		Vector result;
		for (unsigned e = 0; e < elements<T>; ++e)
			result.set(e, static_cast<T>(
				operation(n.get<T>(e), width<T>)));
		return result;
	});
}

template<Binary operation>
[[nodiscard]] Vector map(const Vector &n, const Vector &m,
	unsigned size) noexcept
{
	return by_size(size, [&]<typename T>() noexcept {
		Vector result;
		for (unsigned e = 0; e < elements<T>; ++e)
			result.set(e, static_cast<T>(operation(n.get<T>(e),
				m.get<T>(e), width<T>)));
		return result;
	});
}

template<Ternary operation>
[[nodiscard]] Vector map(const Vector &d, const Vector &n, const Vector &m,
	unsigned size) noexcept
{
	return by_size(size, [&]<typename T>() noexcept {
		Vector result;
		for (unsigned e = 0; e < elements<T>; ++e)
			result.set(e, static_cast<T>(operation(d.get<T>(e),
				n.get<T>(e), m.get<T>(e), width<T>)));
		return result;
	});
}

/* `value` with every element of `size` holding `element`. */
[[nodiscard]] inline Vector replicate(u64 element, unsigned size) noexcept
{
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		result.set_element(e, size, element);
	return result;
}

/* The active elements of `value`, and those of `otherwise` elsewhere. */
[[nodiscard]] inline Vector select(u32 predicate, const Vector &value,
	const Vector &otherwise, unsigned size) noexcept
{
	Vector result = otherwise;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(predicate, e, size))
			result.set_element(e, size, value.element(e, size));
	return result;
}

} // namespace uml::cpu::arm64::detail::sm0
