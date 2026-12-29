<template>
  <Teleport to="body">
    <div
      v-if="isOpen"
      class="fixed inset-0 z-50 flex items-center justify-center p-2 sm:p-4 bg-slate-900/60 backdrop-blur-sm animate-fadeIn"
    >
      <div
        role="dialog"
        aria-modal="true"
        aria-labelledby="backup-modal-title"
        class="w-full max-w-5xl bg-white dark:bg-slate-900 rounded-2xl shadow-2xl border border-slate-200 dark:border-slate-800 overflow-hidden flex flex-col max-h-[92vh]"
      >
        <!-- Modal Header -->
        <div class="px-4 sm:px-6 py-4 border-b border-slate-100 dark:border-slate-800 flex items-center justify-between gap-3 bg-slate-50/70 dark:bg-slate-800/40 shrink-0">
          <div class="flex items-center gap-3 min-w-0">
            <div class="w-10 h-10 rounded-xl bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-200 flex items-center justify-center shrink-0 border border-slate-200 dark:border-slate-700">
              <span class="material-icons text-xl">storage</span>
            </div>
            <div class="min-w-0">
              <h3 id="backup-modal-title" class="text-sm sm:text-base font-bold text-slate-900 dark:text-white truncate">
                Status Backup &amp; Pemulihan Database
              </h3>
              <p class="text-[11px] sm:text-xs text-slate-500 dark:text-slate-400 font-medium">
                Sistem Perlindungan Data GMS (Penyimpanan Lokal &amp; Salinan NAS — lokasi independen diverifikasi terpisah)
              </p>
            </div>
          </div>
          <button
            type="button"
            aria-label="Tutup modal backup"
            @click="closeModal"
            class="w-8 h-8 rounded-lg text-slate-500 hover:text-slate-700 dark:hover:text-slate-200 hover:bg-slate-100 dark:hover:bg-slate-800 flex items-center justify-center transition-colors shrink-0"
          >
            <span class="material-icons text-lg">close</span>
          </button>
        </div>

        <!-- Navigation Tabs -->
        <div class="flex border-b border-slate-100 dark:border-slate-800 px-4 sm:px-6 pt-3 gap-4 sm:gap-6 bg-slate-50/30 dark:bg-slate-800/10 shrink-0 overflow-x-auto">
          <button
            type="button"
            @click="activeTab = 'dashboard'"
            :class="[
              'pb-3 text-xs font-bold transition-all border-b-2 flex items-center gap-1.5 whitespace-nowrap',
              activeTab === 'dashboard'
                ? 'border-emerald-600 text-emerald-700 dark:text-emerald-400'
                : 'border-transparent text-slate-500 hover:text-slate-700 dark:hover:text-slate-300'
            ]"
          >
            <span class="material-icons text-base">dashboard</span>
            Status &amp; Riwayat Backup
          </button>
          <button
            type="button"
            @click="activeTab = 'restore'"
            :class="[
              'pb-3 text-xs font-bold transition-all border-b-2 flex items-center gap-1.5 whitespace-nowrap',
              activeTab === 'restore'
                ? 'border-emerald-600 text-emerald-700 dark:text-emerald-400'
                : 'border-transparent text-slate-500 hover:text-slate-700 dark:hover:text-slate-300'
            ]"
          >
            <span class="material-icons text-base">cloud_upload</span>
            Pemulihan Data (Restore)
          </button>
        </div>

        <!-- Scrollable Body Content -->
        <div class="p-4 sm:p-6 space-y-5 overflow-y-auto flex-1">
          <!-- Action Feedback Banner -->
          <div
            v-if="statusMessage.text"
            role="status"
            data-testid="action-feedback-banner"
            :class="[
              'p-3.5 rounded-xl text-xs font-medium flex items-start gap-2.5 border',
              statusMessage.type === 'error'
                ? 'bg-rose-50 dark:bg-rose-950/30 text-rose-800 dark:text-rose-200 border-rose-200 dark:border-rose-800'
                : statusMessage.type === 'warning'
                  ? 'bg-amber-50 dark:bg-amber-950/30 text-amber-900 dark:text-amber-200 border-amber-200 dark:border-amber-800'
                  : 'bg-emerald-50 dark:bg-emerald-950/30 text-emerald-800 dark:text-emerald-200 border-emerald-200 dark:border-emerald-800'
            ]"
          >
            <span class="material-icons text-lg shrink-0 mt-0.5">
              {{ statusMessage.type === 'error' ? 'error_outline' : statusMessage.type === 'warning' ? 'warning' : 'check_circle' }}
            </span>
            <div class="flex-1">{{ statusMessage.text }}</div>
          </div>

          <!-- TAB 1: DASHBOARD & HISTORY -->
          <div v-if="activeTab === 'dashboard'" class="space-y-5">
            <!-- Loading State -->
            <div
              v-if="isLoading"
              data-testid="backup-loading-state"
              class="p-6 rounded-2xl border border-slate-200 dark:border-slate-800 bg-slate-50 dark:bg-slate-800/40 flex items-center justify-center gap-3 text-slate-600 dark:text-slate-300"
            >
              <span class="material-icons text-xl animate-spin">refresh</span>
              <span class="text-xs font-semibold">Memuat status backup dan bukti pemantauan terbaru...</span>
            </div>

            <template v-else>
              <!-- Load Error Banner with Retry -->
              <div
                v-if="loadError"
                role="alert"
                data-testid="backup-load-error"
                class="p-4 rounded-2xl border border-rose-200 dark:border-rose-800 bg-rose-50/80 dark:bg-rose-950/30 text-rose-900 dark:text-rose-100 flex flex-col sm:flex-row sm:items-center justify-between gap-3"
              >
                <div class="flex items-start gap-2.5">
                  <span class="material-icons text-rose-600 dark:text-rose-400 text-xl shrink-0 mt-0.5">error_outline</span>
                  <div class="text-xs">
                    <div class="font-bold">Gagal Memuat Data Backup</div>
                    <p class="mt-0.5 opacity-90">{{ loadError.message }}</p>
                  </div>
                </div>
                <button
                  type="button"
                  data-testid="retry-load-btn"
                  @click="loadData"
                  class="px-3.5 py-2 rounded-xl bg-rose-600 hover:bg-rose-500 text-white text-xs font-bold transition-colors flex items-center justify-center gap-1.5 shrink-0"
                >
                  <span class="material-icons text-sm">refresh</span>
                  Coba Lagi
                </button>
              </div>

              <!-- 1. Overall Data Protection Banner -->
              <div
                data-testid="overall-status-banner"
                :class="[
                  'p-4 rounded-2xl border flex flex-col lg:flex-row lg:items-center justify-between gap-4',
                  view.overallMeta.bannerClass
                ]"
              >
                <div class="flex items-start gap-3 min-w-0">
                  <span class="material-icons text-2xl shrink-0 mt-0.5" :class="view.overallMeta.textClass">
                    {{ view.overallMeta.icon }}
                  </span>
                  <div class="min-w-0">
                    <div class="flex flex-wrap items-center gap-2">
                      <span class="text-xs font-black uppercase tracking-wider">Status Perlindungan Data</span>
                      <span
                        data-testid="overall-status-badge"
                        :class="['px-2.5 py-0.5 rounded-md text-[11px] font-bold inline-flex items-center gap-1', view.overallMeta.solidBadgeClass]"
                      >
                        {{ view.overallMeta.label }} ({{ view.overallMeta.code }})
                      </span>
                      <span class="px-2 py-0.5 rounded-md text-[10px] font-semibold bg-white/70 dark:bg-slate-900/50 border border-current/15">
                        Sumber: {{ view.sourceLabel }}
                      </span>
                    </div>
                    <p class="text-xs opacity-90 mt-1">{{ view.overallReason }}</p>
                  </div>
                </div>

                <div class="flex flex-wrap items-center gap-2 shrink-0">
                  <button
                    type="button"
                    @click="handleTriggerBackup"
                    :disabled="isActionLoading"
                    class="px-3.5 py-2 rounded-xl bg-emerald-600 hover:bg-emerald-500 active:bg-emerald-700 text-white text-xs font-bold transition-all flex items-center gap-1.5 disabled:opacity-50 disabled:cursor-not-allowed"
                  >
                    <span v-if="isActionLoading" class="material-icons text-sm animate-spin">refresh</span>
                    <span v-else class="material-icons text-sm">backup</span>
                    Backup Now
                  </button>
                  <button
                    type="button"
                    @click="handleDownloadSnapshot"
                    :disabled="isActionLoading"
                    class="px-3.5 py-2 rounded-xl bg-white dark:bg-slate-800 border border-slate-300 dark:border-slate-700 hover:bg-slate-50 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 text-xs font-bold transition-colors flex items-center gap-1.5 disabled:opacity-50 disabled:cursor-not-allowed"
                  >
                    <span v-if="isActionLoading" class="material-icons text-sm animate-spin">refresh</span>
                    <span v-else class="material-icons text-sm">file_download</span>
                    Export JSON
                  </button>
                </div>
              </div>

              <!-- Monitoring Notice (PR-2 feature flag disabled / 401 / 403 / unavailable) -->
              <div
                v-if="monitoringNotice"
                data-testid="monitoring-notice"
                :class="[
                  'px-3.5 py-2.5 rounded-xl border text-[11px] flex items-start gap-2',
                  monitoringState === 'UNAUTHORIZED' || monitoringState === 'FORBIDDEN'
                    ? 'bg-amber-50/70 dark:bg-amber-950/20 border-amber-200 dark:border-amber-800 text-amber-800 dark:text-amber-300'
                    : 'bg-slate-50 dark:bg-slate-800/40 border-slate-200 dark:border-slate-700 text-slate-600 dark:text-slate-300'
                ]"
              >
                <span class="material-icons text-sm shrink-0 mt-0.5">info</span>
                <span>{{ monitoringNotice }}</span>
              </div>

              <!-- 2-4. Key Protection & Timing Cards -->
              <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3.5">
                <!-- Target RPO Resmi -->
                <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Target RPO Resmi</div>
                  <div class="text-lg font-black text-slate-900 dark:text-white mt-1">{{ view.targetRpoHours }} Jam</div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">Target interval 6 jam</div>
                </div>

                <!-- Backup Otomatis Terakhir -->
                <div data-testid="card-auto-backup" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="flex items-center justify-between gap-1">
                    <span class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Backup Otomatis Terakhir</span>
                    <span
                      v-if="view.automaticBackup.isOverdue"
                      data-testid="auto-overdue-badge"
                      class="px-1.5 py-0.5 rounded text-[10px] font-bold border bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800"
                    >
                      Terlambat
                    </span>
                  </div>
                  <div class="text-base font-black text-slate-900 dark:text-white mt-1">
                    {{ view.automaticBackup.age.text }}
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                    {{ view.automaticBackup.timestamp }}
                  </div>
                  <div v-if="view.automaticBackup.isOverdue && view.automaticBackup.overdueText" class="text-[11px] font-semibold text-amber-700 dark:text-amber-400 mt-1">
                    Melewati target 6 jam sebesar {{ view.automaticBackup.overdueText }}
                  </div>
                </div>

                <!-- Titik Pemulihan Lokal Terbaru -->
                <div data-testid="card-local-recovery-point" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Titik Pemulihan Lokal Terbaru</div>
                  <div class="text-base font-black text-slate-900 dark:text-white mt-1">
                    {{ view.localRecoveryPoint.age.text }}
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                    {{ view.localRecoveryPoint.timestamp }}
                  </div>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1">
                    {{ view.localRecoveryPoint.sourceNote }}
                  </div>
                </div>

                <!-- Kapasitas Penyimpanan -->
                <div data-testid="card-storage" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Kapasitas Penyimpanan</div>
                  <div class="text-base font-black text-slate-900 dark:text-white mt-1">
                    {{ view.storage.known && view.storage.percent !== null ? view.storage.percent + '% terpakai' : 'Belum diketahui' }}
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                    Sisa ruang: {{ view.storage.freeText }}
                  </div>
                </div>
              </div>

              <!-- 5-9. Separated Evidence Matrix (Creation, Copy, Integrity, Independent, Restore Drill) -->
              <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-5 gap-3">
                <div data-testid="card-local-status" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Status Backup Lokal</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.localStatusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.localStatusMeta.icon }}</span>
                    {{ view.localStatusMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">Pembuatan file di penyimpanan lokal.</div>
                </div>

                <div data-testid="card-nas-status" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Status Salinan NAS</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.nasStatusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.nasStatusMeta.icon }}</span>
                    {{ view.nasStatusMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">Salinan NAS bukan otomatis salinan independen.</div>
                </div>

                <div data-testid="card-integrity-status" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Verifikasi Integritas</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.integrityMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.integrityMeta.icon }}</span>
                    {{ view.integrityMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">{{ view.integrityNote }}</div>
                </div>

                <div data-testid="card-independent-copy" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Salinan Independen</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.independentCopyMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.independentCopyMeta.icon }}</span>
                    {{ view.independentCopyMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">{{ view.independentCopyNote }}</div>
                </div>

                <div data-testid="card-restore-drill" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Uji Restore Terakhir</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.restoreDrillMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.restoreDrillMeta.icon }}</span>
                    {{ view.restoreDrillMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">
                    {{ view.restoreDrillDate }}
                    <span v-if="view.restoreDrillDurationText !== 'Belum diketahui'"> · {{ view.restoreDrillDurationText }}</span>
                  </div>
                </div>
              </div>

              <!-- Secondary Attempt & Governance Strip -->
              <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-2 px-3.5 py-2.5 rounded-xl bg-slate-50/80 dark:bg-slate-800/30 border border-slate-200/70 dark:border-slate-800 text-[11px] text-slate-600 dark:text-slate-400">
                <div class="flex flex-wrap items-center gap-x-4 gap-y-1">
                  <span>
                    Percobaan backup terakhir:
                    <strong class="text-slate-800 dark:text-slate-200">{{ view.latestAttempt.timestamp }}</strong>
                  </span>
                  <span class="inline-flex items-center gap-1">
                    Status percobaan:
                    <span :class="['px-1.5 py-0.5 rounded border text-[10px] font-bold', getStatusMeta(view.latestAttempt.status).badgeClass]">
                      {{ getStatusMeta(view.latestAttempt.status).label }}
                    </span>
                  </span>
                </div>
                <span class="text-[10px] italic">{{ view.rtoProposedNote }}</span>
              </div>

              <!-- Official Backup History Table -->
              <div class="space-y-3">
                <div class="flex items-center justify-between gap-2">
                  <h4 class="text-xs font-bold text-slate-900 dark:text-white uppercase tracking-wider flex items-center gap-1.5">
                    <span class="material-icons text-sm text-slate-500">history</span>
                    Riwayat Backup Server
                  </h4>
                  <button
                    type="button"
                    @click="loadData"
                    :disabled="isLoading"
                    class="text-xs font-semibold text-emerald-700 dark:text-emerald-400 hover:underline flex items-center gap-1 disabled:opacity-50"
                  >
                    <span class="material-icons text-sm">refresh</span> Muat Ulang
                  </button>
                </div>

                <div class="border border-slate-200 dark:border-slate-800 rounded-xl overflow-x-auto">
                  <table class="w-full min-w-[760px] text-left border-collapse text-xs">
                    <thead class="bg-slate-50 dark:bg-slate-800/70 text-slate-600 dark:text-slate-300 font-bold border-b border-slate-200 dark:border-slate-800">
                      <tr>
                        <th class="py-3 px-3.5">Tanggal &amp; Waktu (WIB)</th>
                        <th class="py-3 px-3.5">Jenis Backup</th>
                        <th class="py-3 px-3.5">Jumlah Record</th>
                        <th class="py-3 px-3.5">Status Lokal</th>
                        <th class="py-3 px-3.5">Status NAS</th>
                        <th class="py-3 px-3.5">Integritas</th>
                        <th class="py-3 px-3.5">Ukuran File</th>
                        <th class="py-3 px-3.5">Keterangan</th>
                        <th class="py-3 px-3.5 text-right">Aksi</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-slate-100 dark:divide-slate-800 text-slate-700 dark:text-slate-300">
                      <tr v-if="backupHistory.length === 0">
                        <td colspan="9" class="py-6 text-center text-slate-500 dark:text-slate-400">
                          {{ loadError ? 'Riwayat backup tidak dapat dimuat.' : 'Belum ada riwayat backup yang tercatat.' }}
                        </td>
                      </tr>
                      <tr
                        v-for="item in backupHistory"
                        :key="item.backupId"
                        class="hover:bg-slate-50/70 dark:hover:bg-slate-800/30 transition-colors"
                      >
                        <td class="py-3 px-3.5 font-medium whitespace-nowrap">
                          {{ formatBackupTimestampWib(item.createdAt) }}
                        </td>
                        <td class="py-3 px-3.5 whitespace-nowrap">
                          <span class="px-2 py-0.5 rounded-md text-[10px] font-bold bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-300 border border-slate-200 dark:border-slate-700">
                            {{ getBackupTypeLabel(item.backupType) }}
                          </span>
                        </td>
                        <td class="py-3 px-3.5 text-[11px] whitespace-nowrap">
                          {{ formatBackupRecordCount(item.recordCounts) }}
                        </td>
                        <td class="py-3 px-3.5 whitespace-nowrap">
                          <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(item.localStatus).badgeClass]">
                            <span class="material-icons text-xs">{{ getStatusMeta(item.localStatus).icon }}</span>
                            {{ getStatusMeta(item.localStatus).label }}
                          </span>
                        </td>
                        <td class="py-3 px-3.5 whitespace-nowrap">
                          <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(item.offsiteStatus).badgeClass]">
                            <span class="material-icons text-xs">{{ getStatusMeta(item.offsiteStatus).icon }}</span>
                            {{ getStatusMeta(item.offsiteStatus).label }}
                          </span>
                        </td>
                        <td class="py-3 px-3.5 text-[11px]">
                          <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(getHistoryIntegrityLabel(item).status).badgeClass]">
                            {{ getHistoryIntegrityLabel(item).label }}
                          </span>
                        </td>
                        <td class="py-3 px-3.5 text-[11px] whitespace-nowrap">
                          {{ formatBackupBytes(item.fileSizeBytes ?? item.dumpSizeBytes ?? null) }}
                        </td>
                        <td class="py-3 px-3.5 text-[11px] text-slate-600 dark:text-slate-400">
                          {{ getHistoryFailureNote(item) }}
                        </td>
                        <td class="py-3 px-3.5 text-right whitespace-nowrap">
                          <button
                            type="button"
                            @click="handleDownloadSnapshot"
                            class="text-emerald-700 dark:text-emerald-400 hover:underline font-semibold text-[11px]"
                          >
                            Unduh
                          </button>
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
            </template>
          </div>

          <!-- TAB 2: SAFE RESTORE WORKFLOW (protected & preserved) -->
          <div v-else-if="activeTab === 'restore'" class="space-y-5">
            <div class="p-4 rounded-xl bg-amber-50 dark:bg-amber-950/30 text-amber-900 dark:text-amber-200 border border-amber-200 dark:border-amber-800 text-xs flex items-start gap-3">
              <span class="material-icons text-amber-600 dark:text-amber-400 text-xl shrink-0 mt-0.5">security</span>
              <div>
                <strong class="font-bold">PROSEDUR RESTORE AMAN BERLAPIS:</strong> Pemulihan database membuat <em>Auto Pre-Restore Snapshot</em> terlebih dahulu sebelum memperbarui data. Tidak ada auto-restore otomatis.
              </div>
            </div>

            <!-- Step 1: File Drop Zone -->
            <div
              @dragover.prevent="isDragging = true"
              @dragleave.prevent="isDragging = false"
              @drop.prevent="handleFileDrop"
              :class="[
                'border-2 border-dashed rounded-2xl p-6 text-center transition-all cursor-pointer relative',
                isDragging
                  ? 'border-emerald-500 bg-emerald-50/50 dark:bg-emerald-950/20'
                  : selectedFile
                    ? 'border-emerald-400 bg-slate-50 dark:bg-slate-800/40'
                    : 'border-slate-300 dark:border-slate-700 hover:border-emerald-500 bg-slate-50/50 dark:bg-slate-800/20'
              ]"
              @click="$refs.fileInput.click()"
            >
              <input ref="fileInput" type="file" accept=".json,.dump" class="hidden" @change="handleFileSelect" />

              <div v-if="!selectedFile" class="space-y-2">
                <div class="w-12 h-12 rounded-xl bg-slate-100 dark:bg-slate-800 text-slate-500 dark:text-slate-400 flex items-center justify-center mx-auto">
                  <span class="material-icons text-2xl">upload_file</span>
                </div>
                <div class="text-xs font-bold text-slate-700 dark:text-slate-200">
                  Seret dan lepaskan file backup `.json` di sini, atau <span class="text-emerald-700 dark:text-emerald-400 underline">pilih file</span>
                </div>
                <p class="text-[10px] text-slate-500 dark:text-slate-400">File Snapshot Backup Resmi GMS (Maks 50MB)</p>
              </div>

              <div v-else class="flex items-center justify-between text-left gap-3">
                <div class="flex items-center gap-3 min-w-0">
                  <span class="material-icons text-emerald-600 text-3xl shrink-0">description</span>
                  <div class="min-w-0">
                    <div class="text-xs font-bold text-slate-900 dark:text-white truncate">{{ selectedFile.name }}</div>
                    <div class="text-[11px] text-slate-500 dark:text-slate-400">{{ formatBackupBytes(selectedFile.size) }}</div>
                  </div>
                </div>
                <button type="button" @click.stop="removeSelectedFile" class="text-xs font-semibold text-rose-600 hover:text-rose-800 p-2 shrink-0">
                  Ganti File
                </button>
              </div>
            </div>

            <!-- Step 2: Parsed Metadata Preview -->
            <div v-if="parsedMetadata" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/60 border border-slate-200 dark:border-slate-700 text-xs space-y-2">
              <div class="font-bold text-slate-900 dark:text-white flex flex-wrap items-center justify-between gap-2 border-b border-slate-200 dark:border-slate-700 pb-2">
                <span>Informasi Metadata Backup</span>
                <span
                  :class="[
                    'text-[10px] px-2 py-0.5 rounded-md border font-mono font-bold',
                    parsedMetadata.checksum
                      ? getStatusMeta('PENDING').badgeClass
                      : getStatusMeta('UNKNOWN').badgeClass
                  ]"
                >
                  {{ parsedMetadata.checksum ? 'Checksum tercatat (verifikasi di server)' : 'Checksum belum tersedia' }}
                </span>
              </div>
              <div class="grid grid-cols-1 sm:grid-cols-2 gap-2 text-[11px] text-slate-600 dark:text-slate-300">
                <div>Dibuat oleh: <span class="font-semibold text-slate-900 dark:text-white">{{ parsedMetadata.createdBy?.name || parsedMetadata.createdBy?.email || 'Belum diketahui' }}</span></div>
                <div>Waktu (WIB): <span class="font-semibold text-slate-900 dark:text-white">{{ formatBackupTimestampWib(parsedMetadata.createdAt) }}</span></div>
                <div>Jumlah Record: <span class="font-semibold text-slate-900 dark:text-white">{{ typeof parsedMetadata.totalRecords === 'number' && Number.isFinite(parsedMetadata.totalRecords) ? parsedMetadata.totalRecords + ' entri' : 'Belum diketahui' }}</span></div>
                <div class="truncate">Checksum: <span class="font-mono text-[10px] text-slate-500">{{ parsedMetadata.checksum ? parsedMetadata.checksum.substring(0, 16) + '...' : 'Belum tersedia' }}</span></div>
              </div>
            </div>

            <!-- Step 3: Pre-Restore Safety Checklists -->
            <div v-if="selectedFile && parsedMetadata" class="space-y-3 p-4 rounded-xl bg-slate-50/50 dark:bg-slate-800/30 border border-slate-200 dark:border-slate-700">
              <div class="text-xs font-bold text-slate-900 dark:text-white">Daftar Periksa Keselamatan:</div>
              <div class="space-y-2 text-xs text-slate-700 dark:text-slate-300">
                <label class="flex items-start gap-2.5 cursor-pointer">
                  <input type="checkbox" v-model="checklist1" class="mt-0.5 rounded text-emerald-600 focus:ring-emerald-500" />
                  <span>Saya memahami bahwa data aktif yang berjalan akan ditimpa dari file backup ini.</span>
                </label>
                <label class="flex items-start gap-2.5 cursor-pointer">
                  <input type="checkbox" v-model="checklist2" class="mt-0.5 rounded text-emerald-600 focus:ring-emerald-500" />
                  <span>Saya telah memastikan checksum file valid dan berasal dari sumber terpercaya.</span>
                </label>
              </div>
            </div>

            <!-- Step 4: Re-Authentication Password & RESTORE prompt -->
            <div v-if="checklist1 && checklist2" class="space-y-3 pt-2">
              <div class="space-y-1">
                <label for="backup-restore-password" class="block text-xs font-bold text-slate-700 dark:text-slate-300">
                  Password Admin <span class="text-rose-600">*</span>
                </label>
                <input
                  id="backup-restore-password"
                  v-model="adminPasswordConfirm"
                  type="password"
                  autocomplete="current-password"
                  placeholder="Masukkan password admin Anda"
                  class="w-full px-3.5 py-2 rounded-xl text-xs bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 focus:outline-none focus:border-emerald-500 text-slate-900 dark:text-white"
                />
              </div>

              <div class="space-y-1">
                <label for="backup-restore-confirm" class="block text-xs font-bold text-slate-700 dark:text-slate-300">
                  Ketik <span class="font-mono text-rose-600 font-black">RESTORE</span> untuk konfirmasi akhir
                </label>
                <input
                  id="backup-restore-confirm"
                  v-model="safetyTextConfirm"
                  type="text"
                  placeholder="RESTORE"
                  class="w-full px-3.5 py-2 rounded-xl text-xs font-mono bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 focus:outline-none focus:border-emerald-500 text-slate-900 dark:text-white uppercase"
                />
              </div>

              <div class="pt-2 flex justify-end">
                <button
                  type="button"
                  @click="handleRestoreDatabase"
                  :disabled="isRestoring || !adminPasswordConfirm || safetyTextConfirm.trim() !== 'RESTORE'"
                  class="px-5 py-2.5 rounded-xl bg-rose-600 hover:bg-rose-500 active:bg-rose-700 text-white text-xs font-bold transition-all flex items-center gap-2 disabled:opacity-40 disabled:cursor-not-allowed"
                >
                  <span v-if="isRestoring" class="material-icons text-base animate-spin">refresh</span>
                  <span v-else class="material-icons text-base">restore</span>
                  {{ isRestoring ? 'Memulihkan Database...' : 'Jalankan Restore Database' }}
                </button>
              </div>
            </div>
          </div>
        </div>

        <!-- Footer -->
        <div class="px-4 sm:px-6 py-3.5 bg-slate-50/70 dark:bg-slate-800/40 border-t border-slate-100 dark:border-slate-800 flex justify-end shrink-0">
          <button
            type="button"
            @click="closeModal"
            class="px-4 py-2 rounded-xl text-xs font-bold text-slate-700 dark:text-slate-200 hover:bg-slate-200/70 dark:hover:bg-slate-700 transition-colors"
          >
            Tutup
          </button>
        </div>
      </div>
    </div>
  </Teleport>
</template>

<script setup>
import { ref, computed, onMounted, watch, onBeforeUnmount } from 'vue'
import { getActivePinia } from 'pinia'
import settingsService from '../services/settingsService'
import { useAuthStore } from '../stores/authStore'
import {
  buildManualBackupFeedback,
  createEmptyBackupStatus,
  formatBackupBytes,
  formatBackupRecordCount,
  formatBackupTimestampWib,
  getBackupTypeLabel,
  getHistoryFailureNote,
  getHistoryIntegrityLabel,
  getStatusMeta,
  mapApiError,
  resolveBackupDashboardView,
} from '../utils/backupStatus'

const props = defineProps({
  isOpen: {
    type: Boolean,
    default: false
  }
})

const emit = defineEmits(['close'])

const authStore = getActivePinia() ? useAuthStore() : null

const activeTab = ref('dashboard')
const isLoading = ref(false)
const isActionLoading = ref(false)
const isRestoring = ref(false)
const isDragging = ref(false)
const selectedFile = ref(null)
const parsedMetadata = ref(null)
const parsedFullBackup = ref(null)

const checklist1 = ref(false)
const checklist2 = ref(false)
const adminPasswordConfirm = ref('')
const safetyTextConfirm = ref('')

const systemStatus = ref(createEmptyBackupStatus())
const backupHistory = ref([])
const monitoringDataProtection = ref(null)
const monitoringOverallStatus = ref(null)
const monitoringState = ref('IDLE') // IDLE | OK | DISABLED | UNAUTHORIZED | FORBIDDEN | UNAVAILABLE
const monitoringNotice = ref('')
const loadError = ref(null)

const statusMessage = ref({
  type: '',
  text: ''
})

let activeRequestId = 0

const view = computed(() =>
  resolveBackupDashboardView({
    legacyStatus: systemStatus.value,
    monitoringDataProtection: monitoringDataProtection.value,
    monitoringState: monitoringState.value,
    monitoringOverallStatus: monitoringOverallStatus.value,
    history: backupHistory.value,
    loadError: loadError.value,
  })
)

const closeModal = () => {
  resetState()
  emit('close')
}

const clearSensitiveRestoreState = () => {
  selectedFile.value = null
  parsedMetadata.value = null
  parsedFullBackup.value = null
  checklist1.value = false
  checklist2.value = false
  adminPasswordConfirm.value = ''
  safetyTextConfirm.value = ''
}

const resetState = () => {
  // Invalidate any in-flight request so stale responses cannot overwrite cleared state.
  activeRequestId += 1
  activeTab.value = 'dashboard'
  isLoading.value = false
  isActionLoading.value = false
  isRestoring.value = false
  isDragging.value = false
  clearSensitiveRestoreState()
  systemStatus.value = createEmptyBackupStatus()
  backupHistory.value = []
  monitoringDataProtection.value = null
  monitoringOverallStatus.value = null
  monitoringState.value = 'IDLE'
  monitoringNotice.value = ''
  loadError.value = null
  statusMessage.value = { type: '', text: '' }
}

const canQueryMonitoring = () => {
  if (!authStore) return true
  return authStore.isAuthenticated && authStore.isAdmin
}

const loadData = async () => {
  const requestId = ++activeRequestId
  isLoading.value = true
  loadError.value = null
  monitoringNotice.value = ''
  // Clear prior data so stale values are never presented as fresh.
  systemStatus.value = createEmptyBackupStatus()
  backupHistory.value = []
  monitoringDataProtection.value = null
  monitoringOverallStatus.value = null
  monitoringState.value = 'IDLE'

  const statusPromise = settingsService.getBackupStatus()
  const historyPromise = settingsService.getBackupHistory()
  const monitoringPromise = canQueryMonitoring()
    ? settingsService.getSystemHealthSummary()
    : Promise.resolve({ __skipped: true })

  const [statusRes, historyRes, monitoringRes] = await Promise.allSettled([
    statusPromise,
    historyPromise,
    monitoringPromise,
  ])

  // Discard stale responses if another request started or modal was closed.
  if (requestId !== activeRequestId) return

  let legacyFailed = null

  if (statusRes.status === 'fulfilled' && statusRes.value?.data) {
    systemStatus.value = statusRes.value.data
  } else if (statusRes.status === 'rejected') {
    legacyFailed = mapApiError(statusRes.reason, 'backup')
  } else {
    legacyFailed = {
      code: 'UNAVAILABLE',
      message: 'Respons status backup tidak valid atau kosong.',
    }
  }

  if (historyRes.status === 'fulfilled' && Array.isArray(historyRes.value?.data)) {
    backupHistory.value = historyRes.value.data
  } else if (historyRes.status === 'rejected') {
    if (!legacyFailed) {
      legacyFailed = mapApiError(historyRes.reason, 'backup')
    }
  }

  if (monitoringRes.status === 'fulfilled') {
    if (monitoringRes.value?.__skipped) {
      monitoringState.value = 'FORBIDDEN'
      monitoringNotice.value = 'Monitoring PR-2 memerlukan sesi ADMIN yang aktif.'
    } else if (monitoringRes.value?.data?.dimensions?.dataProtection) {
      monitoringDataProtection.value = monitoringRes.value.data.dimensions.dataProtection
      monitoringOverallStatus.value = monitoringRes.value.data.overallStatus ?? null
      monitoringState.value = 'OK'
    } else {
      monitoringState.value = 'UNAVAILABLE'
      monitoringNotice.value = 'Data dimensi perlindungan data dari monitoring belum tersedia.'
    }
  } else {
    const mapped = mapApiError(monitoringRes.reason, 'monitoring')
    monitoringState.value = mapped.code
    monitoringNotice.value = mapped.message
  }

  loadError.value = legacyFailed
  isLoading.value = false
}

const handleTriggerBackup = async () => {
  isActionLoading.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const res = await settingsService.triggerBackup('MANUAL_EXPLICIT')
    statusMessage.value = buildManualBackupFeedback(res?.data)
    await loadData()
  } catch (error) {
    statusMessage.value = {
      type: 'error',
      text: error.gmsMessage || error.response?.data?.message || 'Gagal menjalankan backup database.'
    }
  } finally {
    isActionLoading.value = false
  }
}

const handleDownloadSnapshot = async () => {
  isActionLoading.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const response = await settingsService.downloadBackup()
    const blob = new Blob([response.data], { type: 'application/json' })
    const url = window.URL.createObjectURL(blob)
    const link = document.createElement('a')
    link.href = url

    let filename = `GMS_Backup_${new Date().toISOString().replace(/[:.]/g, '-')}.json`
    const disposition = response.headers?.['content-disposition']
    if (disposition && disposition.includes('filename=')) {
      const matches = /filename[^;=\n]*=((['"]).*?\2|[^;\n]*)/.exec(disposition)
      if (matches != null && matches[1]) {
        filename = matches[1].replace(/['"]/g, '')
      }
    }

    link.setAttribute('download', filename)
    document.body.appendChild(link)
    link.click()
    document.body.removeChild(link)
    window.URL.revokeObjectURL(url)

    statusMessage.value = {
      type: 'success',
      text: 'File snapshot backup JSON berhasil diunduh.'
    }
  } catch (error) {
    statusMessage.value = {
      type: 'error',
      text: error.gmsMessage || error.response?.data?.message || 'Gagal mengunduh file backup.'
    }
  } finally {
    isActionLoading.value = false
  }
}

const handleFileSelect = (e) => {
  const file = e.target.files?.[0]
  if (file) processFile(file)
}

const handleFileDrop = (e) => {
  isDragging.value = false
  const file = e.dataTransfer?.files?.[0]
  if (file) processFile(file)
}

const removeSelectedFile = () => {
  clearSensitiveRestoreState()
}

const processFile = (file) => {
  if (!file.name.endsWith('.json') && !file.name.endsWith('.dump')) {
    statusMessage.value = {
      type: 'error',
      text: 'Format file tidak valid. Pilih file resmi GMS `.json` atau `.dump`.'
    }
    return
  }

  selectedFile.value = file
  statusMessage.value = { type: '', text: '' }

  const reader = new FileReader()
  reader.onload = (e) => {
    try {
      const json = JSON.parse(e.target.result)
      if (json.metadata && json.data && json.metadata.system === 'GMS_GATE_MANAGEMENT_SYSTEM') {
        parsedMetadata.value = json.metadata
        parsedFullBackup.value = json
      } else {
        throw new Error('Not an official GMS backup format.')
      }
    } catch {
      statusMessage.value = {
        type: 'error',
        text: 'File JSON rusak atau bukan format backup resmi GMS.'
      }
      removeSelectedFile()
    }
  }
  reader.readAsText(file)
}

const handleRestoreDatabase = async () => {
  if (!parsedFullBackup.value || !adminPasswordConfirm.value) return

  isRestoring.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const res = await settingsService.restoreDatabase(
      parsedFullBackup.value,
      adminPasswordConfirm.value
    )

    statusMessage.value = {
      type: 'success',
      text: `Restore berhasil! ${res.data?.totalRecordsRestored ?? ''} record dipulihkan.`
    }

    setTimeout(() => {
      closeModal()
      window.location.reload()
    }, 2000)
  } catch (error) {
    statusMessage.value = {
      type: 'error',
      text: error.gmsMessage || error.response?.data?.message || 'Gagal melakukan restore database.'
    }
  } finally {
    isRestoring.value = false
  }
}

watch(() => props.isOpen, (newVal) => {
  if (newVal) {
    resetState()
    loadData()
  } else {
    resetState()
  }
})

if (authStore) {
  watch(
    () => [authStore.isAuthenticated, authStore.token],
    ([isAuth]) => {
      if (!isAuth) {
        resetState()
      }
    }
  )
}

onMounted(() => {
  if (props.isOpen) {
    resetState()
    loadData()
  }
})

onBeforeUnmount(() => {
  resetState()
})
</script>
