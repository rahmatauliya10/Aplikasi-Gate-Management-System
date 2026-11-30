const PENDING_TASK_LABELS = {
  'Tindak Lanjut Transaksi': 'Transaction Follow-Up',
  'Pemeriksaan Armada (QC Vehicle)': 'Vehicle Inspection (QC Vehicle)',
  'Timbang Masuk (Gross IN)': 'Weigh-In (Gross IN)',
  'Pemeriksaan Armada & Sampel (QC Verification)': 'Vehicle & Sample Check (QC Verification)',
  'Bongkar Bahan Baku (GBB Unloading)': 'Raw Material Unloading (GBB)',
  'Muat Barang Jadi (GBJ Loading)': 'Finished Goods Loading (GBJ)',
  'Pemeriksaan Pra-Bongkar & Bongkar GSP': 'Pre-Unloading & GSP Unloading',
  'Retest Analisis Laboratorium (QC Retest)': 'Laboratory PA Retest (QC Retest)',
  'Disposisi Mutu Batubara Utility': 'Utility Coal Quality Disposition',
  'Disposisi Mutu Chemical (GSP / Admin)': 'Chemical Quality Disposition (GSP / Admin)',
  'Disposisi Konsesi Checklist Pra-Bongkar GSP': 'GSP Pre-Unloading Concession Disposition',
  'Proses Bongkar GBB Berlangsung': 'GBB Unloading in Progress',
  'Proses Muat GBJ Berlangsung': 'GBJ Loading in Progress',
  'Proses Bongkar/Receiving GSP Berlangsung': 'GSP Unloading / Receiving in Progress',
  'Timbang Keluar (Gross OUT)': 'Weigh-Out (Gross OUT)',
  'Timbang Keluar (Tare OUT)': 'Weigh-Out (Tare OUT)',
  'Pemeriksaan Laboratorium Masuk (QC Material)': 'Incoming Material Lab Check (QC Material)',
  'Pemeriksaan Akhir & Gate Out': 'Final Inspection & Gate Out',
  'Timbang Keluar Kendaraan Ditolak': 'Weigh-Out Rejected Vehicle',
  'Gate Out Kendaraan Ditolak': 'Gate Out Rejected Vehicle',
}

/** Translate known backend pending-task labels into English while preserving unknown strings. */
export function formatPendingTask(task) {
  const raw = String(task || '').trim()
  if (!raw) return 'Pending Operational Action'
  if (PENDING_TASK_LABELS[raw]) return PENDING_TASK_LABELS[raw]
  const fallbackMatch = raw.match(/^Tindak Lanjut Transaksi \((.+)\)$/)
  if (fallbackMatch) return `Transaction Follow-Up (${fallbackMatch[1]})`
  return raw
}

/** Format elapsed minutes into readable compact units (e.g., 45m, 3h 15m, 4d 22h). */
export function formatReminderDuration(durationMinutes) {
  const mins = Number(durationMinutes)
  if (!Number.isFinite(mins) || mins < 0) return '0m'
  const total = Math.floor(mins)
  if (total < 60) return `${total}m`
  const hours = Math.floor(total / 60)
  const remMins = total % 60
  if (hours < 24) return remMins > 0 ? `${hours}h ${remMins}m` : `${hours}h`
  const days = Math.floor(hours / 24)
  const remHours = hours % 24
  return remHours > 0 ? `${days}d ${remHours}h` : `${days}d`
}
