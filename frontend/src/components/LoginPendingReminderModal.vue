<template>
  <transition
    enter-active-class="transition duration-300 ease-out"
    enter-from-class="opacity-0 scale-95"
    enter-to-class="opacity-100 scale-100"
    leave-active-class="transition duration-200 ease-in"
    leave-from-class="opacity-100 scale-100"
    leave-to-class="opacity-0 scale-95"
  >
    <div
      v-if="isVisible"
      id="login-pending-reminder-modal"
      class="fixed inset-0 z-50 flex items-center justify-center p-4 bg-slate-900/60 backdrop-blur-xs"
    >
      <div
        class="relative bg-white rounded-2xl border border-slate-200/90 max-w-lg w-full overflow-hidden animate-in fade-in zoom-in-95 duration-200"
        style="box-shadow: 0 24px 56px -12px rgba(15, 23, 42, 0.22);"
      >
        <!-- Top Brand Accent Rule -->
        <div class="h-1 w-full bg-gradient-to-r from-[#4A8BDF] via-[#3A6ABF] to-[#A0006D]"></div>

        <!-- Modal Header (Light Architectural Surface Matching App Palette) -->
        <div class="px-6 py-4 bg-slate-50/90 border-b border-slate-200/80 flex items-center justify-between gap-4">
          <div class="flex items-center gap-3 min-w-0">
            <div class="w-10 h-10 rounded-xl bg-[#E6F0FA] border border-[#CCE0F5] flex items-center justify-center text-[#3A6ABF] shrink-0">
              <span class="material-icons text-xl">pending_actions</span>
            </div>
            <div class="min-w-0">
              <div class="text-[10px] font-bold uppercase tracking-[0.16em] text-[#3A6ABF]">Operational Reminder</div>
              <h3 class="text-base font-bold text-slate-900 tracking-tight truncate">
                Tasks Requiring Action
              </h3>
            </div>
          </div>
          <button
            type="button"
            @click="handleDismiss"
            class="w-8 h-8 rounded-lg flex items-center justify-center text-slate-400 hover:text-slate-700 hover:bg-slate-200/60 transition-colors shrink-0"
            aria-label="Close reminder"
          >
            <span class="material-icons text-lg">close</span>
          </button>
        </div>

        <!-- Content -->
        <div class="p-6 space-y-5">
          <div>
            <p class="text-sm text-slate-600 font-medium">
              Hello <strong class="text-slate-900 font-semibold">{{ authStore.user?.name || 'Operator' }}</strong>,
            </p>
            <p class="text-sm text-slate-700 mt-1 leading-relaxed">
              You have
              <span class="font-bold text-slate-900 tabular-nums">
                {{ reminderStore.needActionCount }} {{ reminderStore.needActionCount === 1 ? 'transaction' : 'transactions' }}
              </span>
              awaiting your operational action.
            </p>
          </div>

          <!-- Unified Industrial Metric Strip -->
          <div class="grid grid-cols-3 divide-x divide-slate-200 rounded-xl border border-slate-200 bg-slate-50/70 overflow-hidden">
            <div class="px-3.5 py-3">
              <div class="flex items-center gap-1.5 text-[10px] uppercase tracking-wider text-slate-500 font-semibold">
                <span class="w-1.5 h-1.5 rounded-full bg-rose-600 shrink-0"></span>
                <span>Action Needed</span>
              </div>
              <div class="text-xl font-bold text-slate-900 font-mono tabular-nums mt-1">{{ reminderStore.summary.needAction }}</div>
            </div>
            <div class="px-3.5 py-3">
              <div class="flex items-center gap-1.5 text-[10px] uppercase tracking-wider text-slate-500 font-semibold">
                <span class="w-1.5 h-1.5 rounded-full bg-[#4A8BDF] shrink-0"></span>
                <span>In Progress</span>
              </div>
              <div class="text-xl font-bold text-slate-900 font-mono tabular-nums mt-1">{{ reminderStore.summary.inProgress }}</div>
            </div>
            <div class="px-3.5 py-3">
              <div class="flex items-center gap-1.5 text-[10px] uppercase tracking-wider text-slate-500 font-semibold">
                <span class="w-1.5 h-1.5 rounded-full bg-amber-600 shrink-0"></span>
                <span>SLA Overdue</span>
              </div>
              <div class="text-xl font-bold font-mono tabular-nums mt-1" :class="reminderStore.summary.overdue > 0 ? 'text-rose-700' : 'text-slate-900'">
                {{ reminderStore.summary.overdue }}
              </div>
            </div>
          </div>

          <!-- Top Pending Items Preview -->
          <div class="space-y-2">
            <div class="text-[11px] font-semibold text-slate-500 uppercase tracking-wider">Top Priority</div>
            <div
              v-for="item in topNeedActionItems"
              :key="item.id"
              class="relative pl-3.5 pr-3 py-2.5 rounded-xl border border-slate-200 bg-white flex items-center justify-between gap-3 text-xs overflow-hidden"
            >
              <div
                class="absolute left-0 top-0 bottom-0 w-1"
                :class="item.isOverdue ? 'bg-rose-600' : 'bg-[#4A8BDF]'"
              ></div>
              <div class="flex items-center gap-2.5 min-w-0">
                <span
                  v-if="item.dailySequence"
                  class="px-1.5 py-0.5 rounded bg-[#E6F0FA] text-[#2A4A9F] border border-[#CCE0F5] font-mono tabular-nums text-[10px] font-bold shrink-0"
                >
                  {{ formatSeq(item.dailySequence) }}
                </span>
                <div class="min-w-0">
                  <div class="font-semibold text-slate-900 truncate">{{ item.licensePlate }} · {{ formatTask(item.pendingTask) }}</div>
                  <div class="text-[11px] text-slate-500 font-mono truncate">{{ item.transactionNumber }}</div>
                </div>
              </div>
              <span
                class="text-[11px] font-mono font-semibold tabular-nums shrink-0 px-2 py-0.5 rounded-md"
                :class="item.isOverdue ? 'bg-rose-50 text-rose-700 border border-rose-200/80' : 'text-slate-500 bg-slate-100'"
              >
                {{ formatAge(item.durationMinutes) }} ago
              </span>
            </div>
          </div>
        </div>

        <!-- Footer Actions -->
        <div class="px-6 py-4 bg-slate-50/90 border-t border-slate-200/80 flex items-center justify-between gap-3">
          <button
            id="login-reminder-dismiss-btn"
            @click="handleDismiss"
            class="px-4 py-2 rounded-xl text-xs font-semibold text-slate-600 hover:text-slate-900 hover:bg-slate-200/70 transition-colors active:scale-[0.98]"
          >
            Later
          </button>
          <button
            id="login-reminder-view-all-btn"
            @click="handleViewAll"
            class="px-5 py-2.5 rounded-xl text-xs font-bold text-white bg-[#3A6ABF] hover:bg-[#2A4A9F] shadow-sm transition-all active:scale-[0.98] flex items-center gap-2 whitespace-nowrap"
          >
            <span>View All Transactions</span>
            <span class="material-icons text-sm">arrow_forward</span>
          </button>
        </div>
      </div>
    </div>
  </transition>
</template>

<script setup>
import { computed } from 'vue'
import { useRouter } from 'vue-router'
import { useAuthStore } from '../stores/authStore'
import { useReminderStore } from '../stores/reminderStore'
import { useToast } from '../composables/useToast'
import { navigateToReminder } from '../services/reminderNavigation'
import { formatArrivalSequence } from '../utils/arrivalSequence'
import { formatPendingTask, formatReminderDuration } from '../utils/reminderDisplay'

const router = useRouter()
const authStore = useAuthStore()
const reminderStore = useReminderStore()

const isVisible = computed(() => {
  return (
    authStore.isAuthenticated &&
    reminderStore.needActionCount > 0 &&
    !reminderStore.isLoginModalDismissed
  )
})

const topNeedActionItems = computed(() => {
  return reminderStore.reminders
    .filter(r => r.category === 'NEED_ACTION' || r.isMyAction)
    .slice(0, 3)
})

const formatSeq = (seq) => formatArrivalSequence(seq)
const formatTask = (task) => formatPendingTask(task)
const formatAge = (minutes) => formatReminderDuration(minutes)

const handleDismiss = () => {
  reminderStore.dismissLoginModal()
}

const toast = useToast()
const handleViewAll = () => navigateToReminder({
  item: topNeedActionItems.value[0],
  router,
  user: authStore.user,
  markAsRead: reminderStore.markAsRead,
  onSuccess: reminderStore.dismissLoginModal,
  warn: toast.warning,
})
</script>
