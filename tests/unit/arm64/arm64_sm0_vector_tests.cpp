// SPDX-License-Identifier: GPL-2.0-or-later
/* SVE outside streaming mode at the bridge, on both engines: the words
 * cpu/arm64/detail/sm0_execute.hpp accepts run between ordinary ones with the
 * registers, flags, faults and single steps of any other instruction, on a
 * host with and without SME, and P0-P15 stay the task's own
 * (runtime/sve_task_state.hpp) while this test plays the guest kernel: across
 * faults, other tasks on the vCPU, system calls and signals. What each SVE
 * instruction computes is not this test's matter. */
#include "cpu/arm64/detail/sm0_vector.hpp"
#include "jit_test_support.hpp"
#include "require.hpp"
#include "runtime/sve_task_state.hpp"
#include "runtime_test_route.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <span>
#include <utility>
#include <vector>

namespace {

using uml::emulator::tests::enter_arm64_guest;
using uml::emulator::tests::jit_available;
using uml::emulator::tests::JitBacking;
using uml::emulator::tests::JitMapping;
using uml::testing::GuestRegisterImage;
using uml::testing::require;
namespace sve = uml::runtime::sve;

using Entry = decltype(&darwin_uml_jit_enter_guest);

constexpr std::size_t page = DARWIN_UML_GUEST_PAGE_SIZE;
constexpr std::uint64_t code_base = 0x91'0000;
constexpr std::uint64_t data_base = code_base + page;
constexpr std::uint64_t stack_top = code_base + 7U * page;
/* Pages 0 to 6 are mapped: code, data and stack; 7 is not. */
constexpr std::size_t mapped_pages = 7;

constexpr std::uint32_t svc = 0xd400'0001U;
constexpr std::uint32_t ptrue_p0_all = 0x2518'e3e0U;
constexpr std::uint32_t ptrue_p1_vl8 = 0x2518'e101U;
constexpr std::uint32_t ptrues_p2_vl8 = 0x2519'e102U;
constexpr std::uint32_t ld1b_z0_p0_x0 = 0xa400'a000U;
constexpr std::uint32_t ld1b_z0_p1_x0 = 0xa400'a400U;
constexpr std::uint32_t st1b_z1_p0_x1 = 0xe400'e021U;
constexpr std::uint32_t add_z1_z0_z0 = 0x0420'0001U;
constexpr std::uint32_t cmp_x3_x3 = 0xeb03'007fU;
constexpr std::uint32_t cset_x4_eq = 0x9a9f'17e4U;
constexpr std::uint32_t cset_x5_mi = 0x9a9f'57e5U;
constexpr std::uint32_t add_x6_x6_1 = 0x9100'04c6U;
constexpr std::uint32_t mov_x8_sigreturn = 0xd280'1168U;
constexpr std::uint32_t mrs_x7_fpsr = 0xd53b'4427U;

/* STR Pn, [X2, #n, MUL VL]: two bytes at X2 + 2n. */
[[nodiscard]] constexpr std::uint32_t str_p(unsigned index) noexcept
{
	return 0xe580'0040U | (index << 10) | index;
}

/* One address space with `code` in its first page. */
class Space final {
public:
	explicit Space(std::span<const std::uint32_t> code)
		: generation_{next_generation_++}, backing_{mapped_pages},
		  mapping_{generation_, code_base, backing_, mapped_pages}
	{
		for (std::size_t index = 0; index < code.size(); ++index)
			backing_.put32(index * sizeof(std::uint32_t), code[index]);
	}

	[[nodiscard]] int enter(Entry entry, GuestRegisterImage &image)
	{
		return enter_arm64_guest(image, generation_, entry);
	}

	template<class T>
	void put(std::uint64_t address, const T &value)
	{
		backing_.put(address - code_base,
			std::as_bytes(std::span{&value, std::size_t{1}}));
	}

	template<class T>
	[[nodiscard]] T get(std::uint64_t address) const
	{
		T value{};
		backing_.get(address - code_base,
			std::as_writable_bytes(std::span{&value, std::size_t{1}}));
		return value;
	}

private:
	static inline unsigned long next_generation_ = 41000;
	unsigned long generation_;
	JitBacking backing_;
	JitMapping mapping_;
};

/* A task that starts at code word `index`. */
[[nodiscard]] GuestRegisterImage task(std::size_t index = 0)
{
	GuestRegisterImage image{};
	image.registers.pc = code_base + index * sizeof(std::uint32_t);
	image.registers.sp = stack_top - 64U;
	image.registers.x[0] = data_base;
	image.registers.x[1] = data_base + 256U;
	image.registers.x[2] = data_base + 512U;
	return image;
}

[[nodiscard]] std::array<std::uint8_t, 16> bytes_from(unsigned seed)
{
	std::array<std::uint8_t, 16> bytes{};
	for (unsigned index = 0; index < bytes.size(); ++index)
		bytes[index] = static_cast<std::uint8_t>(seed + index * 7U);
	return bytes;
}

[[nodiscard]] std::uint64_t code_at(std::size_t index)
{
	return code_base + index * sizeof(std::uint32_t);
}

/* The words run between ordinary ones: registers and flags pass through them
 * both ways, and Z is V. */
void words_run_among_ordinary_ones(Entry entry)
{
	const std::array code{cmp_x3_x3, ptrue_p0_all, ld1b_z0_p0_x0,
		add_z1_z0_z0, add_x6_x6_1, st1b_z1_p0_x1, cset_x4_eq,
		ptrues_p2_vl8, cset_x5_mi, str_p(0), str_p(2), str_p(3), svc};
	Space space{code};
	const auto source = bytes_from(3);
	space.put(data_base, source);
	space.put(data_base + 512U + 6U, std::uint16_t{0x5a5a});
	auto image = task();
	image.registers.x[6] = 41;
	require(space.enter(entry, image) == DARWIN_UML_EVENT_SYSCALL);
	require(image.registers.pc == code_at(code.size()));
	require(image.registers.x[4] == 1U && image.registers.x[5] == 1U &&
		image.registers.x[6] == 42U);
	/* PTRUES tests its result against itself: N alone, for one not empty. */
	require((image.registers.pstate & 0xf000'0000U) == 0x8000'0000U);
	auto doubled = source;
	for (auto &byte : doubled)
		byte = static_cast<std::uint8_t>(byte * 2U);
	require(space.get<std::array<std::uint8_t, 16>>(data_base + 256U) ==
		doubled);
	require(std::memcmp(&image.fp.vectors[0], source.data(), 16) == 0);
	require(std::memcmp(&image.fp.vectors[1], doubled.data(), 16) == 0);
	require(space.get<std::uint16_t>(data_base + 512U) == 0xffffU);
	require(space.get<std::uint16_t>(data_base + 516U) == 0x00ffU);
	require(space.get<std::uint16_t>(data_base + 518U) == 0U);
}

/* Cumulative FP flags raised before an SVE word are still there after it,
 * whichever register the engine keeps them in. */
void floating_point_status_survives(Entry entry)
{
	const std::array code{0x1e60'1802U /* fdiv d2, d0, d0 */, ptrue_p0_all,
		add_z1_z0_z0, 0x1e63'2863U /* fadd d3, d3, d3 */, mrs_x7_fpsr, svc};
	Space space{code};
	auto image = task();
	require(space.enter(entry, image) == DARWIN_UML_EVENT_SYSCALL);
	require(image.registers.x[7] == 1U); // 0/0: invalid operation
	require((image.fp.fpsr & 0x9fU) == 1U);
}

/* An SVE word the library does not execute is the illegal-instruction event
 * at its own PC, with everything before it done. */
void other_words_are_undefined(Entry entry)
{
	constexpr std::uint32_t unallocated = 0x0583'ffe0U;
	require(!uml::cpu::arm64::detail::sm0_vector_word(unallocated));
	const std::array code{ptrue_p0_all, add_x6_x6_1, unallocated, svc};
	Space space{code};
	auto image = task();
	require(space.enter(entry, image) == DARWIN_UML_EVENT_ILLEGAL_INSTRUCTION);
	require(image.registers.pc == code_at(2) && image.registers.x[6] == 1U);
}

/* A fault names the first active byte that does not translate and leaves
 * everything as it was; the predicates are there when the word runs again.
 * An inactive byte on an unmapped page is no access. */
void faults_keep_the_predicates(Entry entry)
{
	const std::array code{ptrue_p0_all, ptrue_p1_vl8, ld1b_z0_p1_x0,
		ld1b_z0_p0_x0, st1b_z1_p0_x1, str_p(0), str_p(1), svc};
	Space space{code};
	const auto end = code_base + mapped_pages * page;
	auto image = task();
	image.registers.x[0] = end - 8U;
	image.registers.x[1] = end - 5U;
	std::memset(&image.fp.vectors[1], 0x77, 16);
	space.put(end - 8U, std::uint64_t{0x1122'3344'5566'7788ULL});
	require(space.enter(entry, image) == DARWIN_UML_EVENT_FAULT);
	require(image.registers.pc == code_at(3));
	require(image.registers.fault.address == end);
	require(image.registers.fault.error_code != DARWIN_UML_FAULT_WRITE);
	std::array<std::uint64_t, 2> z0{};
	std::memcpy(z0.data(), &image.fp.vectors[0], 16);
	require(z0[0] == 0x1122'3344'5566'7788ULL && z0[1] == 0U);
	require(sve::mark(image.registers.compat_tls) != 0U);

	/* The kernel resolves the fault: here, by another address. */
	image.registers.x[0] = data_base;
	const auto source = bytes_from(90);
	space.put(data_base, source);
	require(space.enter(entry, image) == DARWIN_UML_EVENT_FAULT);
	require(image.registers.pc == code_at(4));
	require(image.registers.fault.address == end);
	require(image.registers.fault.error_code == DARWIN_UML_FAULT_WRITE);
	require(std::memcmp(&image.fp.vectors[0], source.data(), 16) == 0);
	/* A store that faults writes nothing. */
	require(space.get<std::uint64_t>(end - 8U) == 0x1122'3344'5566'7788ULL);

	image.registers.x[1] = data_base + 256U;
	require(space.enter(entry, image) == DARWIN_UML_EVENT_SYSCALL);
	require(space.get<std::uint8_t>(data_base + 256U + 15U) == 0x77U);
	require(space.get<std::uint16_t>(data_base + 512U) == 0xffffU);
	require(space.get<std::uint16_t>(data_base + 514U) == 0x00ffU);
}

/* A task sees no other task's predicates on the vCPU they share, and a system
 * call leaves its own zero, in its registers and in the block fork copies. */
void predicates_are_the_tasks_own(Entry entry)
{
	const std::array code{ptrue_p0_all, 0xf940'0009U /* ldr x9, [x0] */,
		str_p(0), svc, str_p(0), svc};
	Space space{code};
	auto first = task();
	first.registers.x[0] = code_base + mapped_pages * page;
	require(space.enter(entry, first) == DARWIN_UML_EVENT_FAULT);
	const auto kept = first.registers.compat_tls[2][1];
	require(kept != 0U);

	auto second = task(4);
	second.registers.x[2] = data_base + 1024U;
	space.put(data_base + 1024U, std::uint16_t{0x5a5a});
	require(space.enter(entry, second) == DARWIN_UML_EVENT_SYSCALL);
	require(space.get<std::uint16_t>(data_base + 1024U) == 0U);
	require(second.registers.compat_tls[2][1] == 0U);

	first.registers.x[0] = data_base;
	require(space.enter(entry, first) == DARWIN_UML_EVENT_SYSCALL);
	require(space.get<std::uint16_t>(data_base + 512U) == 0xffffU);
	for (const auto &pair : first.registers.compat_tls)
		require(pair[0] == 0U && pair[1] == 0U);
	require(space.enter(entry, first) == DARWIN_UML_EVENT_SYSCALL);
	require(space.get<std::uint16_t>(data_base + 512U) == 0U);
}

/* PSTATE.SS retires one instruction an entry, whichever it is. */
void single_steps_retire_one_word(Entry entry)
{
	const std::array code{ptrue_p0_all, ld1b_z0_p0_x0, add_z1_z0_z0,
		st1b_z1_p0_x1, str_p(0), svc};
	Space space{code};
	space.put(data_base, bytes_from(1));
	auto image = task();
	for (std::size_t index = 0; index + 1U < code.size(); ++index) {
		image.registers.pstate |= 0x0020'0000U;
		require(space.enter(entry, image) == DARWIN_UML_EVENT_BREAKPOINT);
		require(image.registers.fault.trap_number == 0x32);
		require(image.registers.pc == code_at(index + 1U));
	}
	require(space.get<std::uint8_t>(data_base + 256U + 1U) == 16U);
	require(space.get<std::uint16_t>(data_base + 512U) == 0xffffU);
}

/* setup_rt_frame() as the arm64 guest kernel does it, for a handler at code
 * word `handler`: the records hold the FPSIMD state alone. */
[[nodiscard]] std::uint64_t deliver_signal(Space &space,
	GuestRegisterImage &image, std::size_t handler)
{
	auto &registers = image.registers;
	const std::uint64_t frame = (registers.sp - 4688U - 16U) & ~15ULL;
	const std::array<std::byte, 4688> zero{};
	space.put(frame, zero);
	const std::array<std::uint64_t, 2> saved{registers.sp, registers.pc};
	space.put(frame + sve::frame_sp_offset, saved);
	const std::array<std::uint32_t, 2> fpsimd{0x4650'8001U, 528U};
	space.put(frame + sve::frame_records_offset, fpsimd);
	registers.sp = frame;
	registers.pc = code_at(handler);
	registers.lr = DARWIN_UML_SIGRETURN_TRAMPOLINE;
	return frame;
}

/* sys_rt_sigreturn(), of the state this test's programs need. */
void return_from_signal(Space &space, GuestRegisterImage &image)
{
	require(image.registers.x[8] == 139U);
	const auto saved = space.get<std::array<std::uint64_t, 2>>(
		image.registers.sp + sve::frame_sp_offset);
	image.registers.sp = saved[0];
	image.registers.pc = saved[1];
	image.registers.x[8] = 0;
}

/* A handler starts with zero predicates and uses its own, and what it
 * interrupted gets the old ones back, through the restorer and through the
 * host's trampoline, for one signal and for two delivered at one exit. */
void signals_save_and_restore_the_predicates(Entry entry)
{
	constexpr std::size_t handler = 8;
	const std::array code{ptrue_p0_all, ptrue_p1_vl8,
		0xf940'0009U /* ldr x9, [x0] */, str_p(0), str_p(1), str_p(2), svc,
		0xd503'201fU,
		/* handler: */
		str_p(0), str_p(1), ptrue_p1_vl8, 0x2558'e3e2U /* ptrue p2.h */,
		0xb400'004aU /* cbz x10, 1f */, 0xd65f'03c0U /* ret */,
		mov_x8_sigreturn, svc};
	for (const bool trampoline : {false, true})
		for (const bool nested : {false, true}) {
			Space space{code};
			auto image = task();
			image.registers.x[0] = code_base + mapped_pages * page;
			image.registers.x[10] = trampoline ? 1U : 0U;
			require(space.enter(entry, image) == DARWIN_UML_EVENT_FAULT);
			(void)deliver_signal(space, image, handler);
			if (nested)
				(void)deliver_signal(space, image, handler);
			for (int level = nested ? 2 : 1; level > 0; --level) {
				space.put(data_base + 512U, std::uint32_t{0x5a5a'5a5aU});
				require(space.enter(entry, image) ==
					DARWIN_UML_EVENT_SYSCALL);
				require(space.get<std::uint32_t>(data_base + 512U) == 0U);
				return_from_signal(space, image);
				if (level > 1)
					image.registers.lr = DARWIN_UML_SIGRETURN_TRAMPOLINE;
			}
			require(image.registers.pc == code_at(2));
			image.registers.x[0] = data_base;
			require(space.enter(entry, image) == DARWIN_UML_EVENT_SYSCALL);
			require(image.registers.pc == code_at(7));
			require(space.get<std::uint16_t>(data_base + 512U) == 0xffffU);
			require(space.get<std::uint16_t>(data_base + 514U) == 0x00ffU);
			require(space.get<std::uint16_t>(data_base + 516U) == 0U);
		}
}

/* A signal that finds no predicate state leaves none behind, and a tracer
 * that moves the PC, which makes no frame, does not drop the state. */
void other_changes_of_pc_are_no_signal(Entry entry)
{
	const std::array code{ptrue_p0_all, 0xf940'0009U /* ldr x9, [x0] */,
		str_p(0), svc};
	Space space{code};
	auto image = task();
	image.registers.x[0] = code_base + mapped_pages * page;
	require(space.enter(entry, image) == DARWIN_UML_EVENT_FAULT);
	image.registers.pc = code_at(2);
	require(space.enter(entry, image) == DARWIN_UML_EVENT_SYSCALL);
	require(space.get<std::uint16_t>(data_base + 512U) == 0xffffU);

	require(space.enter(entry, image = task(2)) == DARWIN_UML_EVENT_SYSCALL);
	require(space.get<std::uint16_t>(data_base + 512U) == 0U);
}

void run(const char *name, Entry entry)
{
	words_run_among_ordinary_ones(entry);
	floating_point_status_survives(entry);
	other_words_are_undefined(entry);
	faults_keep_the_predicates(entry);
	predicates_are_the_tasks_own(entry);
	single_steps_retire_one_word(entry);
	signals_save_and_restore_the_predicates(entry);
	other_changes_of_pc_are_no_signal(entry);
	std::printf("%s: SVE outside streaming mode ran\n", name);
}

/* The host's record goes nowhere the kernel's records reach, and a frame
 * without room, or whose record is not the host's, gives no state. */
void frame_records_are_respected()
{
	struct Memory final {
		std::vector<std::byte> bytes = std::vector<std::byte>(8192);
		bool read(std::uint64_t address, std::span<std::byte> out)
		{
			if (address + out.size() > bytes.size())
				return false;
			std::memcpy(out.data(), bytes.data() + address, out.size());
			return true;
		}
		bool write(std::uint64_t address, std::span<const std::byte> in)
		{
			if (address + in.size() > bytes.size())
				return false;
			std::memcpy(bytes.data() + address, in.data(), in.size());
			return true;
		}
	};
	const auto head = [](Memory &memory, std::uint64_t offset,
				  std::uint32_t magic, std::uint32_t size) {
		const std::array record{magic, size};
		require(memory.write(sve::frame_records_offset + offset,
			std::as_bytes(std::span{record})));
	};
	sve::State state;
	state.predicates[3] = 0x1234;
	state.ffr = 7;
	sve::Block block{};
	sve::store(block, state, 0x4000, 0x7000);
	const std::array<std::uint64_t, 2> saved{0x7000, 0x4000};
	/* The end of the last kernel record, and whether the host's fits. */
	for (const auto &[end, fits] : std::initializer_list<
		     std::pair<std::uint32_t, bool>>{
		     {528, true}, {4016, true}, {4032, false}, {4080, false}}) {
		Memory memory;
		require(memory.write(sve::frame_sp_offset,
			std::as_bytes(std::span{saved})));
		head(memory, 0, 0x4650'8001U, 528);
		if (end > 528)
			head(memory, 528, 0x5441'5a01U, end - 528);
		const auto before = memory.bytes;
		require(sve::move_to_signal_frame(block, 0, memory));
		require((memory.bytes != before) == fits);
		require(std::memcmp(memory.bytes.data(), before.data(),
			sve::frame_state_offset) == 0);
		sve::Block restored{};
		sve::return_from_signal(restored, 0, memory);
		require((sve::mark(restored) != 0U) == fits);
		if (fits)
			require(std::memcmp(&restored, &block, sizeof(block)) == 0);
	}
	/* No frame, a frame of another context, a cycle, no memory. */
	Memory memory;
	require(!sve::move_to_signal_frame(block, 0, memory));
	require(!sve::move_to_signal_frame(block, 8, memory));
	require(!sve::move_to_signal_frame(block, 1U << 20, memory));
	sve::Block none{};
	sve::return_from_signal(none, 0, memory);
	require(sve::mark(none) == 0U);
}

} // namespace

int main()
{
	const uml::testing::RuntimeTestRoute runtime_route;
	frame_records_are_respected();
	run("gadgets", darwin_uml_static_enter_guest);
	if (jit_available())
		run("jit", darwin_uml_jit_enter_guest);
	return 0;
}
