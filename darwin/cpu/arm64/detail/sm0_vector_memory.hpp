// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/detail/sm0_vector_machine.hpp"
#include "memory/guest_address_space.hpp"
#include "uml_darwin_abi.h"

#include <algorithm>

/*
 * The SVE loads and stores outside streaming mode (sm0_vector.cpp). A handler
 * lists the active elements of its access in the architecture's order, checks
 * that every byte of them translates, and only then moves data, so a fault
 * changes nothing. An element that lies within a page moves as one host
 * access, which keeps an aligned one single-copy atomic.
 */

namespace uml::cpu::arm64::detail::sm0::memory_access {

using ::uml::memory::MemoryAccess;

inline constexpr u64 page_size = DARWIN_UML_GUEST_PAGE_SIZE;

struct Element final {
	u64 address{};
	/* The register of the transfer list, and the element in it. */
	u8 transfer{};
	u8 index{};
};

/* LD4 and ST4 of bytes move the most elements. */
struct Elements final {
	std::array<Element, 64> list;
	unsigned count{};

	void add(u64 address, unsigned transfer, unsigned index) noexcept
	{
		list[count++] = {address, static_cast<u8>(transfer),
			static_cast<u8>(index)};
	}
};

/* Guest memory for one word, with the last page's translation kept. */
class Window final {
public:
	Window(Machine &machine, MemoryAccess kind) noexcept
		: machine_(machine), kind_(kind)
	{
	}

	/* Whether every byte translates; the first that does not is the
	 * fault. */
	[[nodiscard]] bool reach(u64 address, unsigned size) noexcept
	{
		if (host(address) == nullptr)
			return fault(address);
		const u64 last = address + size - 1U;
		if (page(last) != page(address) && host(page(last)) == nullptr)
			return fault(page(last));
		return true;
	}

	[[nodiscard]] u64 load(u64 address, unsigned size) noexcept
	{
		if (page(address) != page(address + size - 1U)) {
			u64 value = 0;
			for (unsigned i = 0; i < size; ++i)
				value |= static_cast<u64>(*host(address + i))
					<< (i * 8U);
			return value;
		}
		const std::byte *source = host(address);
		switch (size) {
		case 1: return read<u8>(source);
		case 2: return read<u16>(source);
		case 4: return read<u32>(source);
		default: return read<u64>(source);
		}
	}

	void store(u64 address, unsigned size, u64 value) noexcept
	{
		if (page(address) != page(address + size - 1U)) {
			for (unsigned i = 0; i < size; ++i)
				write(host(address + i),
					static_cast<u8>(value >> (i * 8U)));
			return;
		}
		std::byte *target = host(address);
		switch (size) {
		case 1: write(target, static_cast<u8>(value)); break;
		case 2: write(target, static_cast<u16>(value)); break;
		case 4: write(target, static_cast<u32>(value)); break;
		default: write(target, value); break;
		}
	}

private:
	[[nodiscard]] static constexpr u64 page(u64 address) noexcept
	{
		return address & ~(page_size - 1U);
	}

	template<typename T>
	[[nodiscard]] static T read(const std::byte *source) noexcept
	{
		T value;
		std::memcpy(&value, source, sizeof(value));
		return value;
	}

	template<typename T>
	void write(std::byte *target, T value) noexcept
	{
		std::memcpy(target, &value, sizeof(value));
		machine_.memory.stored(target, sizeof(value));
	}

	[[nodiscard]] std::byte *host(u64 address) noexcept
	{
		if (base_ == nullptr || page(address) != page_) {
			std::byte *found =
				machine_.memory.translate(address, kind_);
			if (found == nullptr)
				return nullptr;
			/* Only the bytes from `address` on are known. */
			page_ = page(address);
			first_ = address;
			base_ = found;
			return found;
		}
		if (address < first_) {
			std::byte *found =
				machine_.memory.translate(address, kind_);
			if (found != nullptr) {
				first_ = address;
				base_ = found;
			}
			return found;
		}
		return base_ + (address - first_);
	}

	[[nodiscard]] bool fault(u64 address) noexcept
	{
		machine_.result = {.event = Sm0Event::memory_fault,
			.alignment = false,
			.access = kind_,
			.fault_address = address};
		return false;
	}

	Machine &machine_;
	MemoryAccess kind_;
	u64 page_{};
	u64 first_{};
	std::byte *base_{};
};

/* The scalar base Xn or SP. A misaligned SP faults when an element is active;
 * without one the architecture leaves the check open, and there is none. */
[[nodiscard]] inline bool scalar_base(Machine &m, u32 word, bool any,
	MemoryAccess kind, u64 &base) noexcept
{
	base = m.cpu.read_register(rn(word), true);
	if (rn(word) != 31U || !any || (base & 15U) == 0U)
		return true;
	m.result = {.event = Sm0Event::memory_fault,
		.alignment = true,
		.access = kind,
		.fault_address = base};
	return false;
}

/* The shape of the elements an access moves, as log2 of bytes. */
struct Shape final {
	unsigned element{};
	unsigned memory{};
	bool sign_extended{};
	unsigned registers{1};
};

inline void load_elements(Machine &m, u32 word, const Elements &active_ones,
	Shape shape) noexcept
{
	Window window{m, MemoryAccess::read};
	const unsigned size = 1U << shape.memory;
	for (unsigned i = 0; i < active_ones.count; ++i)
		if (!window.reach(active_ones.list[i].address, size))
			return;
	std::array<Vector, 4> loaded{};
	for (unsigned i = 0; i < active_ones.count; ++i) {
		const auto &element = active_ones.list[i];
		u64 value = window.load(element.address, size);
		if (shape.sign_extended)
			value = static_cast<u64>(sx(value, size * 8U));
		loaded[element.transfer].set_element(element.index,
			shape.element, value);
	}
	for (unsigned r = 0; r < shape.registers; ++r)
		m.set_z(rd(word) + r, loaded[r]);
}

inline void store_elements(Machine &m, u32 word, const Elements &active_ones,
	Shape shape) noexcept
{
	Window window{m, MemoryAccess::write};
	const unsigned size = 1U << shape.memory;
	for (unsigned i = 0; i < active_ones.count; ++i)
		if (!window.reach(active_ones.list[i].address, size))
			return;
	std::array<Vector, 4> source{};
	for (unsigned r = 0; r < shape.registers; ++r)
		source[r] = m.z(rd(word) + r);
	for (unsigned i = 0; i < active_ones.count; ++i) {
		const auto &element = active_ones.list[i];
		window.store(element.address, size,
			source[element.transfer].element(element.index,
				shape.element));
	}
}

template<bool store>
void transfer(Machine &m, u32 word, const Elements &active_ones,
	Shape shape) noexcept
{
	if constexpr (store)
		store_elements(m, word, active_ones, shape);
	else
		load_elements(m, word, active_ones, shape);
}

/* The dtype field of the contiguous and the broadcasting loads. */
[[nodiscard]] constexpr Shape load_shape(unsigned dtype) noexcept
{
	const unsigned memory = dtype >> 2U;
	const unsigned element = dtype & 3U;
	if (memory > element)
		return {3U - element, 3U - memory, true};
	return {element, memory, false};
}

/* The contiguous words, with a scalar or an immediate index. */
enum class Contiguous : u8 {
	/* LD1 and ST1, whose elements may be wider than their memory. */
	load,
	store,
	/* LD2 to LD4 and LDNT1, ST2 to ST4 and STNT1. */
	load_structure,
	store_structure,
};

template<Contiguous kind, bool immediate>
void contiguous(Machine &m, u32 word) noexcept
{
	constexpr bool store = kind == Contiguous::store ||
		kind == Contiguous::store_structure;
	Shape shape;
	if constexpr (kind == Contiguous::load)
		shape = load_shape(bits(word, 21, 4));
	else if constexpr (kind == Contiguous::store)
		shape = {bits(word, 21, 2), bits(word, 23, 2)};
	else
		shape = {bits(word, 23, 2), bits(word, 23, 2), false,
			bits(word, 21, 2) + 1U};
	const unsigned count = vector_size >> shape.element;
	const u32 governing = m.p(pg(word)) & element_bits(shape.element);
	u64 address = 0;
	if (!scalar_base(m, word, governing != 0U,
		    store ? MemoryAccess::write : MemoryAccess::read, address))
		return;
	if constexpr (immediate)
		address += static_cast<u64>(sx(bits(word, 16, 4), 4) *
			static_cast<i64>(count * shape.registers))
			<< shape.memory;
	else
		address += m.x(rm(word)) << shape.memory;
	Elements list;
	for (unsigned e = 0; e < count; ++e)
		for (unsigned r = 0; r < shape.registers; ++r) {
			if (active(governing, e, shape.element))
				list.add(m.cpu.untag_data_address(address), r, e);
			address += u64{1} << shape.memory;
		}
	transfer<store>(m, word, list, shape);
}

/* LD1R: one element from memory in every active element. */
inline void load_broadcast(Machine &m, u32 word) noexcept
{
	const Shape shape =
		load_shape((bits(word, 23, 2) << 2) | bits(word, 13, 2));
	const u32 governing = m.p(pg(word)) & element_bits(shape.element);
	if (governing == 0U) {
		m.set_z(rd(word), {});
		return;
	}
	u64 address = 0;
	if (!scalar_base(m, word, true, MemoryAccess::read, address))
		return;
	address = m.cpu.untag_data_address(
		address + (static_cast<u64>(bits(word, 16, 6)) << shape.memory));
	Window window{m, MemoryAccess::read};
	const unsigned size = 1U << shape.memory;
	if (!window.reach(address, size))
		return;
	u64 value = window.load(address, size);
	if (shape.sign_extended)
		value = static_cast<u64>(sx(value, size * 8U));
	m.set_z(rd(word), select(governing, replicate(value, shape.element), {},
		shape.element));
}

/* LD1RQ: a quadword in every quadword, which at this vector length is a
 * contiguous load. */
template<bool immediate>
void load_quadword(Machine &m, u32 word) noexcept
{
	const unsigned size = bits(word, 23, 2);
	const u32 governing = m.p(pg(word)) & element_bits(size);
	u64 address = 0;
	if (!scalar_base(m, word, governing != 0U, MemoryAccess::read, address))
		return;
	if constexpr (immediate)
		address += static_cast<u64>(sx(bits(word, 16, 4), 4) * 16);
	else
		address += m.x(rm(word)) << size;
	Elements list;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(governing, e, size))
			list.add(m.cpu.untag_data_address(address +
				(static_cast<u64>(e) << size)), 0, e);
	load_elements(m, word, list, {size, size, false});
}

/* How a gather or a scatter forms its addresses. */
enum class Offsets : u8 {
	/* Xn or SP plus the elements of Zm: whole, or their low 32 bits
	 * extended as the xs bit says. */
	whole,
	extended,
	/* The elements of Zn plus an immediate, or plus Xm. */
	immediate,
	scalar,
};

/* `size` is the element's, `scaled` multiplies an offset by the memory's
 * size, and `xs` is the position of the xs bit. */
template<bool store, Offsets offsets, unsigned size, bool scaled, unsigned xs>
void scattered(Machine &m, u32 word) noexcept
{
	Shape shape{size, bits(word, 23, 2), false};
	if constexpr (!store) {
		constexpr unsigned unsigned_bit =
			offsets == Offsets::scalar && size == 2U ? 13U : 14U;
		shape.sign_extended = !bit(word, unsigned_bit);
	}
	const u32 governing = m.p(pg(word)) & element_bits(size);
	u64 base = 0;
	if constexpr (offsets == Offsets::immediate)
		base = static_cast<u64>(rm(word)) << shape.memory;
	else if constexpr (offsets == Offsets::scalar)
		base = m.x(rm(word));
	else if (!scalar_base(m, word, governing != 0U,
			 store ? MemoryAccess::write : MemoryAccess::read, base))
		return;
	constexpr bool vector_base = offsets == Offsets::immediate ||
		offsets == Offsets::scalar;
	const Vector vector = m.z(vector_base ? rn(word) : rm(word));
	Elements list;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		if (!active(governing, e, size))
			continue;
		u64 offset = vector.element(e, size);
		if constexpr (offsets == Offsets::extended)
			offset = bit(word, xs) ?
				static_cast<u64>(sx(offset, 32)) :
				offset & mask(32);
		if constexpr (scaled)
			offset <<= shape.memory;
		list.add(m.cpu.untag_data_address(base + offset), 0, e);
	}
	transfer<store>(m, word, list, shape);
}

} // namespace uml::cpu::arm64::detail::sm0::memory_access
