<template>
  <div class="relative" ref="bellContainer">
    <!-- Bell Trigger Button -->
    <button
      id="pending-reminder-bell-btn"
      @click="toggleDropdown"
      class="relative w-12 h-12 flex items-center justify-center rounded-2xl bg-white border border-slate-100 text-slate-500 hover:text-[#3A6ABF] hover:border-[#CCE0F5] hover:shadow-lg transition-all duration-300 active:scale-90 group"
      :class="{ 'border-amber-200 bg-amber-50/30 text-amber-600': reminderStore.overdueCount > 0 }"
      title="Pending Task Reminders"
    >
      <span class="material-icons text-2xl group-hover:rotate-12 transition-transform">
        {{ reminderStore.needActionCount > 0 ? 'notifications_active' : 'notifications_none' }}
      </span>

      <!-- Urgent / Overdue Ping indicator -->
      <span
        v-if="reminderStore.overdueCount > 0"
        class="absolute -top-1 -right-1 flex h-3 w-3"
      >
        <span class="animate-ping absolute inline-flex h-full w-full rounded-full bg-red-400 opacity-75"></span>
        <span class="relative inline-flex rounded-full h-3 w-3 bg-red-500"></span>
      </span>

      <!-- Need Action Badge -->
      <span
        v-if="reminderStore.needActionCount > 0"
        id="pending-reminder-badge"
        class="absolute top-2 right-2 flex h-5 min-w-[20px] px-1 items-center justify-center rounded-full bg-rose-600 text-[10px] font-black text-white border-2 border-white shadow-md animate-in fade-in"
      >
        {{ reminderStore.needActionCount > 99 ? '99+' : reminderStore.needActionCount }}
      </span>
    </button>

    <!-- Dropdown Panel -->
    <transition
      enter-active-class="transition duration-200 ease-out"
      enter-from-class="transform scale-95 opacity-0 translate-y-2"
      enter-to-class="transform scale-100 opacity-100 translate-y-0"
      leave-active-class="transition duration-150 ease-in"
      leave-from-class="transform scale-100 opacity-100 translate-y-0"
      leave-to-class="transform scale-95 opacity-0 translate-y-2"
    >
      <div
        v-if="isOpen"
        id="pending-reminder-dropdown"
        class="absolute right-0 mt-3 w-96 sm:w-[440px] max-w-[calc(100vw-24px)] bg-white rounded-2xl border border-slate-200/90 overflow-hidden z-50 flex flex-col max-h-[85vh]"
        style="box-shadow: 0 20px 45px -10px rgba(15, 23, 42, 0.16);"
      >
        <div class="h-1 w-full bg-gradient-to-r from-[#4A8BDF] via-[#3A6ABF] to-[#A0006D] shrink-0"></div>

        <!-- Panel Header (Light Architectural Surface) -->
        <div class="p-4 bg-slate-50/90 border-b border-slate-200/80 shrink-0">
          <div class="flex items-center justify-between">
            <div class="flex items-center gap-2.5">
              <div class="w-8 h-8 rounded-lg bg-[#E6F0FA] border border-[#CCE0F5] flex items-center justify-center text-[#3A6ABF]">
                <span class="material-icons text-lg">alarm</span>
              </div>
              <div>
                <h4 class="text-xs font-bold tracking-wider uppercase text-slate-900">Pending Tasks</h4>
                <p class="text-[11px] text-slate-500 font-medium">Transactions requiring operational action</p>
              </div>
            </div>
            <div class="flex items-center gap-1">
              <button
                @click="refresh"
                :disabled="reminderStore.isLoading"
                class="p-1.5 rounded-lg text-slate-500 hover:text-slate-900 hover:bg-slate-200/60 transition-colors"
                title="Refresh Reminders"
              >
                <span class="material-icons text-sm" :class="{ 'animate-spin': reminderStore.isLoading }">refresh</span>
              </button>
              <button
                v-if="reminderStore.needActionCount > 0"
                @click="reminderStore.markAllAsRead"
                class="px-2 py-1 rounded-lg text-[10px] font-bold text-[#3A6ABF] hover:text-[#2A4A9F] hover:bg-[#E6F0FA] transition-colors"
              >
                Mark as Read
              </button>
            </div>
          </div>

          <!-- Summary Strip -->
          <div class="grid grid-cols-4 divide-x divide-slate-200 mt-3 rounded-xl bg-white border border-slate-200 text-center overflow-hidden">
            <div class="p-2">
              <div class="flex items-center justify-center gap-1 text-[9px] uppercase tracking-wider text-slate-500 font-bold">
                <span class="w-1.5 h-1.5 rounded-full bg-rose-600"></span><span>Action</span>
              </div>
              <div class="text-sm font-bold text-slate-900 font-mono tabular-nums mt-0.5">{{ reminderStore.summary.needAction }}</div>
            </div>
            <div class="p-2">
              <div class="flex items-center justify-center gap-1 text-[9px] uppercase tracking-wider text-slate-500 font-bold">
                <span class="w-1.5 h-1.5 rounded-full bg-[#4A8BDF]"></span><span>Active</span>
              </div>
              <div class="text-sm font-bold text-slate-900 font-mono tabular-nums mt-0.5">{{ reminderStore.summary.inProgress }}</div>
            </div>
            <div class="p-2">
              <div class="flex items-center justify-center gap-1 text-[9px] uppercase tracking-wider text-slate-500 font-bold">
                <span class="w-1.5 h-1.5 rounded-full bg-slate-400"></span><span>Waiting</span>
              </div>
              <div class="text-sm font-bold text-slate-900 font-mono tabular-nums mt-0.5">{{ reminderStore.summary.waitingOther }}</div>
            </div>
            <div class="p-2">
              <div class="flex items-center justify-center gap-1 text-[9px] uppercase tracking-wider text-slate-500 font-bold">
                <span class="w-1.5 h-1.5 rounded-full bg-amber-600"></span><span>Overdue</span>
              </div>
              <div class="text-sm font-bold font-mono tabular-nums mt-0.5" :class="reminderStore.summary.overdue > 0 ? 'text-rose-700' : 'text-slate-900'">{{ reminderStore.summary.overdue }}</div>
            </div>
          </div>
        </div>

        <!-- Filter Tabs -->
        <div class="flex items-center px-3 py-2 bg-slate-50/70 border-b border-slate-200/80 gap-1 overflow-x-auto text-[11px] font-bold shrink-0 hide-scrollbar">
          <button
            v-for="tab in tabs"
            :key="tab.key"
            @click="activeTab = tab.key"
            class="px-2.5 py-1 rounded-lg transition-all shrink-0 flex items-center gap-1.5"
            :class="activeTab === tab.key ? 'bg-white text-[#2A4A9F] shadow-xs border border-[#CCE0F5]' : 'text-slate-500 hover:text-slate-800'"
          >
            <span>{{ tab.label }}</span>
            <span
              v-if="tab.count > 0"
              class="px-1.5 py-0.2 rounded-full text-[9px] font-black tabular-nums"
              :class="activeTab === tab.key ? 'bg-[#E6F0FA] text-[#2A4A9F]' : 'bg-slate-200 text-slate-600'"
            >
              {{ tab.count }}
            </span>
          </button>
        </div>

        <!-- Reminder Cards List -->
        <div class="flex-1 overflow-y-auto p-3 space-y-2.5 bg-slate-50/40">
          <div v-if="filteredReminders.length === 0" class="py-10 text-center">
            <div class="w-12 h-12 mx-auto rounded-xl bg-emerald-50 text-emerald-600 border border-emerald-100 flex items-center justify-center mb-2.5">
              <span class="material-icons text-2xl">task_alt</span>
            </div>
            <p class="text-xs font-bold text-slate-700">No tasks in this category</p>
            <p class="text-[11px] text-slate-400 mt-0.5">All operational stages are under control.</p>
          </div>

          <div
            v-for="item in filteredReminders"
            :key="item.id"
            class="p-3 rounded-xl border transition-all duration-200 bg-white shadow-xs hover:shadow-md relative overflow-hidden group"
            :class="[
              item.isOverdue
                ? 'border-rose-200 hover:border-rose-300'
                : item.category === 'NEED_ACTION'
                ? 'border-[#CCE0F5] hover:border-[#99C1EB]'
                : 'border-slate-200 hover:border-slate-300'
            ]"
          >
            <!-- Overdue / Action indicator accent bar -->
            <div
              v-if="item.isOverdue"
              class="absolute top-0 left-0 bottom-0 w-1 bg-rose-600"
            ></div>
            <div
              v-else-if="item.category === 'NEED_ACTION'"
              class="absolute top-0 left-0 bottom-0 w-1 bg-[#4A8BDF]"
            ></div>

            <div class="pl-2">
              <!-- Top Row: Arrival Seq Badge + Plate + Process Badge -->
              <div class="flex items-center justify-between gap-2 mb-1.5">
                <div class="flex items-center gap-2 flex-wrap">
                  <span
                    v-if="item.dailySequence"
                    class="px-2 py-0.5 rounded-md bg-[#E6F0FA] border border-[#CCE0F5] text-[#2A4A9F] font-mono tabular-nums text-[11px] font-bold tracking-tight"
                    title="Arrival Queue Number"
                  >
                    {{ formatSeq(item.dailySequence) }}
                  </span>
                  <span class="text-xs font-black text-slate-900 tracking-tight">
                    {{ item.licensePlate }}
                  </span>
                  <span
                    class="px-1.5 py-0.2 text-[9px] font-black rounded uppercase tracking-wider"
                    :class="getProcessBadgeClass(item.processType)"
                  >
                    {{ item.processType }}
                  </span>
                </div>

                <!-- Overdue Pill -->
                <span
                  v-if="item.isOverdue"
                  class="px-1.5 py-0.5 rounded-md bg-rose-50 text-rose-700 border border-rose-200 text-[9px] font-bold tracking-wider uppercase flex items-center gap-1 font-mono tabular-nums"
                >
                  <span class="material-icons text-[10px]">warning</span>
                  SLA Overdue ({{ formatAge(item.durationMinutes) }})
                </span>
                <span
                  v-else
                  class="text-[10px] font-semibold font-mono tabular-nums text-slate-500"
                >
                  {{ formatAge(item.durationMinutes) }}
                  <span v-if="item.slaMinutes" class="text-slate-400">/ SLA: {{ item.slaMinutes }}m</span>
                </span>
              </div>

              <!-- Main Task Description -->
              <div class="mb-2">
                <h5 class="text-xs font-bold text-slate-800 leading-snug">
                  {{ formatTask(item.pendingTask) }}
                </h5>
                <p class="text-[10px] text-slate-400 font-mono mt-0.5">
                  {{ item.transactionNumber }} · Status: <span class="font-medium text-slate-600">{{ item.status }}</span>
                </p>
              </div>

              <!-- Bottom Row: PIC info + Action Button + Snooze -->
              <div class="flex items-center justify-between pt-2 border-t border-slate-100 gap-2">
                <div class="text-[10px] text-slate-500 flex items-center gap-1.5">
                  <span>PIC: </span>
                  <span class="font-bold text-slate-700">{{ item.responsibleRole }}</span>
                  <span
                    v-if="reminderStore.isSnoozed(item.id)"
                    class="px-1.5 py-0.2 rounded bg-amber-50 border border-amber-200 text-amber-700 text-[9px] font-bold"
                  >
                    Snoozed
                  </span>
                </div>

                <div class="flex items-center gap-1.5">
                  <button
                    v-if="reminderStore.isSnoozed(item.id)"
                    @click.stop="reminderStore.unsnoozeReminder(item.id)"
                    class="px-2 py-1 rounded-lg bg-slate-100 hover:bg-slate-200 text-slate-600 text-[10px] font-bold transition-colors"
                  >
                    Unsnooze
                  </button>
                  <button
                    v-else
                    @click.stop="reminderStore.snoozeReminder(item.id, 30)"
                    class="px-2 py-1 rounded-lg text-slate-500 hover:text-slate-800 hover:bg-slate-100 text-[10px] font-semibold transition-colors"
                    title="Snooze this notification for 30 minutes"
                  >
                    Snooze 30m
                  </button>

                  <button
                    @click="navigateToTransaction(item)"
                    class="px-3 py-1 rounded-lg text-[11px] font-bold text-white transition-all duration-200 flex items-center gap-1 shadow-xs active:scale-[0.98]"
                    :class="item.category === 'NEED_ACTION' ? 'bg-[#3A6ABF] hover:bg-[#2A4A9F]' : 'bg-slate-700 hover:bg-slate-800'"
                  >
                    <span>Open Transaction</span>
                    <span class="material-icons text-xs">arrow_forward</span>
                  </button>
                </div>
              </div>
            </div>
          </div>
        </div>

        <!-- Panel Footer -->
        <div class="p-2.5 bg-slate-50 border-t border-slate-200/80 flex items-center justify-between text-[11px] text-slate-500 shrink-0">
          <span class="font-medium">Total: {{ reminderStore.summary.total }} active</span>
          <button
            @click="isOpen = false"
            class="px-2.5 py-1 text-slate-600 hover:text-slate-900 font-bold"
          >
            Close
          </button>
        </div>
      </div>
    </transition>
  </div>
</template>

<script setup>
import { ref, computed, onMounted, onUnmounted } from 'vue'
import { useRouter } from 'vue-router'
import { useReminderStore } from '../stores/reminderStore'
import { useAuthStore } from '../stores/authStore'
import { useToast } from '../composables/useToast'
import { navigateToReminder } from '../services/reminderNavigation'
import { formatArrivalSequence } from '../utils/arrivalSequence'
import { formatPendingTask, formatReminderDuration } from '../utils/reminderDisplay'

const router = useRouter()
const reminderStore = useReminderStore()
const isOpen = ref(false)
const activeTab = ref('NEED_ACTION')
const bellContainer = ref(null)

let pollTimer = null

const tabs = computed(() => [
  { key: 'NEED_ACTION', label: 'Action Needed', count: reminderStore.summary.needAction },
  { key: 'IN_PROGRESS', label: 'In Progress', count: reminderStore.summary.inProgress },
  { key: 'WAITING_OTHER_PROCESS', label: 'Waiting', count: reminderStore.summary.waitingOther },
  { key: 'OVERDUE', label: 'Overdue', count: reminderStore.summary.overdue },
  { key: 'ALL', label: 'All', count: reminderStore.summary.total }
])

const filteredReminders = computed(() => {
  if (activeTab.value === 'ALL') {
    return reminderStore.reminders
  }
  if (activeTab.value === 'OVERDUE') {
    return reminderStore.reminders.filter(r => r.isOverdue || r.category === 'OVERDUE')
  }
  if (activeTab.value === 'NEED_ACTION') {
    return reminderStore.reminders.filter(r => r.category === 'NEED_ACTION' || r.isMyAction)
  }
  return reminderStore.reminders.filter(r => r.category === activeTab.value)
})

const formatSeq = (seq) => formatArrivalSequence(seq)
const formatTask = (task) => formatPendingTask(task)
const formatAge = (minutes) => formatReminderDuration(minutes)

const toggleDropdown = () => {
  isOpen.value = !isOpen.value
  if (isOpen.value) {
    reminderStore.fetchReminders()
  }
}

const refresh = () => {
  reminderStore.fetchReminders()
}

const authStore = useAuthStore()
const toast = useToast()
const navigateToTransaction = (item) => navigateToReminder({
  item,
  router,
  user: authStore.user,
  markAsRead: reminderStore.markAsRead,
  onSuccess: () => { isOpen.value = false },
  warn: toast.warning,
})

const getProcessBadgeClass = (proc) => {
  switch (proc) {
    case 'GBB': return 'bg-emerald-100 text-emerald-800'
    case 'GBJ': return 'bg-blue-100 text-blue-800'
    case 'GSP': return 'bg-amber-100 text-amber-800'
    default: return 'bg-slate-100 text-slate-800'
  }
}

// Click outside handling
const handleClickOutside = (e) => {
  if (bellContainer.value && !bellContainer.value.contains(e.target)) {
    isOpen.value = false
  }
}

onMounted(() => {
  reminderStore.fetchReminders()
  // Refresh reminders every 60 seconds
  pollTimer = setInterval(() => {
    reminderStore.fetchReminders()
  }, 60000)
  document.addEventListener('click', handleClickOutside)
})

onUnmounted(() => {
  if (pollTimer) clearInterval(pollTimer)
  document.removeEventListener('click', handleClickOutside)
})
</script>
