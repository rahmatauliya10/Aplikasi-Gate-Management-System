<template>
  <section class="space-y-4" data-testid="pa-correction-editor">
    <header class="p-3 rounded-xl bg-slate-50 border border-slate-200 space-y-2 text-xs">
      <h4 class="font-black text-slate-800">GSP PA Analysis Result Correction · Round {{ record?.testRound }} · Revision {{ record?.revision }}</h4>
      <p>Original tester: {{ record?.testedBy?.name || record?.testedById || '—' }} · {{ record?.testedAt || '—' }}</p>
      <p>Stored result: {{ record?.result || '—' }} / {{ record?.status || '—' }}. Correction does not alter transaction status or grant disposition approval.</p>
      <p v-if="legacy" class="text-amber-800" data-testid="legacy-spec-warning">Original historical specification is unavailable. Preview uses the verified current operational specification, not the historical specification.</p>
      <p v-else>Specification basis: {{ record?.specSnapshot?.provider?.version || '—' }} · {{ record?.specSnapshot?.provider?.documentSource || '—' }}</p>
    </header>
    <p v-if="!profile || ambiguous" class="text-xs text-rose-700">PA profile or target cannot be determined safely. Correction is disabled.</p>
    <template v-else>
      <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
        <label v-for="field in fields" :key="field.key" class="space-y-1 text-xs font-bold text-slate-700">
          <span>{{ field.label }}</span>
          <select v-if="field.options" :id="`pa-correction-${field.key}`" v-model="form[field.key]" :disabled="disabled" class="w-full h-10 px-2 border rounded-lg bg-white">
            <option value="">— Not available / unchanged —</option>
            <option v-for="option in optionsFor(field)" :key="option" :value="option">{{ formatOptionLabel(option) }}</option>
          </select>
          <input v-else :id="`pa-correction-${field.key}`" v-model="form[field.key]" type="number" step="any" :disabled="disabled" class="w-full h-10 px-2 border rounded-lg font-mono" />
        </label>
      </div>
      <p v-if="validationError" class="text-xs text-rose-700">{{ validationError }}</p>
      <div v-if="preview" class="p-3 rounded-xl border border-blue-200 bg-blue-50 text-xs space-y-2" data-testid="pa-correction-preview">
        <p class="font-black">Server preview: {{ preview.result }} / {{ preview.status }}</p>
        <p>Basis: {{ preview.evaluationSource }} · {{ preview.specSnapshot?.provider?.version }}</p>
        <p class="font-bold text-amber-900">Previous disposition is preserved as history and requires review; it does not automatically apply to corrected results.</p>
        <label v-if="legacy" class="flex gap-2 items-start"><input id="pa-correction-ack" v-model="acknowledged" type="checkbox" :disabled="disabled" />I understand and approve explicit evaluation using the specification at the time of correction.</label>
      </div>
      <p v-if="previewError" class="text-xs text-rose-700">{{ previewError }}</p>
      <div class="flex flex-wrap justify-end gap-2">
        <button type="button" class="px-3 py-2 rounded-lg bg-slate-100 text-xs font-bold" :disabled="disabled" @click="reset">Reset PA</button>
        <button type="button" class="px-3 py-2 rounded-lg bg-blue-600 text-white text-xs font-bold disabled:opacity-50" :disabled="disabled || !dirty || !!validationError" @click="requestPreview">Preview evaluation</button>
        <button type="button" class="px-3 py-2 rounded-lg bg-amber-600 text-white text-xs font-bold disabled:opacity-50" :disabled="disabled || !ready" @click="useCorrection">Apply PA correction</button>
      </div>
    </template>
  </section>
</template>

<script setup>
import { computed, reactive, ref, watch } from 'vue'
import { buildPaCorrectionPatch } from '../../utils/correctionPayload'
import { resolvePaEditorProfile } from '../../utils/paCurrentSelector'
const props = defineProps({ record: Object, transaction: Object, preview: Object, previewError: String, loading: Boolean, ambiguous: Boolean })
const emit = defineEmits(['preview', 'item', 'invalidate', 'dirty'])
const profile = computed(() => resolvePaEditorProfile(props.record, props.transaction))
const legacy = computed(() => !props.record?.specSnapshot)
const disabled = computed(() => props.loading || props.ambiguous || !props.record?.id)
const form = reactive({})
const acknowledged = ref(false)
const OPTION_LABELS = {
  'Kering (Tidak Basah)': 'Dry (Not Wet)',
  'Basah (Kandungan Air Berlebih)': 'Wet (Excessive Moisture)',
  'Hitam': 'Black',
  'Hitam Kecoklatan': 'Brownish Black',
  'Coklat': 'Brown',
  'Coklat Terang / Pudar': 'Light Brown / Faded',
  'Hitam Mengkilap': 'Glossy Black',
  'Mudah Lapuk': 'Friable / Brittle',
  'Kusam / Pudar': 'Dull / Faded',
  'Tidak ada kontaminasi batuan maupun tanah': 'No rock or soil contamination',
  'Terkontaminasi batuan dan tanah': 'Contaminated with rock and soil',
  'Kuning': 'Yellow',
  'Coklat Jernih': 'Clear Brown',
  'Keruh': 'Cloudy',
  'Hitam Pekat': 'Pitch Black',
  'Jernih': 'Clear',
  'Berwarna': 'Colored',
  'Tidak ada kontaminasi': 'No contamination',
  'Ada kontaminasi': 'Contamination detected',
  'Kemasan & label tidak rusak': 'Packaging & label intact',
  'Kemasan rusak / Segel terbuka': 'Packaging damaged / Seal broken',
}
const formatOptionLabel = (val) => OPTION_LABELS[val] || val
const select = (key, label, options, group) => ({ key, label, options, group })
const number = (key, label) => ({ key, label })
const fields = computed(() => {
  const p = props.record?.parameters || {}
  if (profile.value === 'COAL_PA') return [
    select(Object.hasOwn(p, 'calorieBand') ? 'calorieBand' : Object.hasOwn(p, 'targetCalorie') ? 'targetCalorie' : 'calorieBand', 'Target calorie', ['COAL_5600_6000', 'COAL_GT_6000']),
    select('kondisi', 'Condition', ['Kering (Tidak Basah)', 'Basah (Kandungan Air Berlebih)'], 'visual'),
    select('warna', 'Color', ['Hitam', 'Hitam Kecoklatan', 'Coklat', 'Coklat Terang / Pudar'], 'visual'),
    select('levelRank', 'Level / rank', ['High Rank Coal', 'Medium Rank Coal', 'Low Rank Coal', 'Lignite / Non-Boiler Grade'], 'visual'),
    select('kilap', 'Luster', ['Hitam Mengkilap', 'Hitam Kecoklatan', 'Mudah Lapuk', 'Kusam / Pudar'], 'visual'),
    select('bahanPengotor', 'Impurities', ['Tidak ada kontaminasi batuan maupun tanah', 'Terkontaminasi batuan dan tanah'], 'visual'),
    number(Object.hasOwn(p, 'moisture') ? 'moisture' : 'totalMoisture', 'Total moisture (%)'),
  ]
  const sensory = [select('visual', 'Visual condition', profile.value === 'PAC_PA' ? ['Kuning', 'Coklat Jernih', 'Keruh', 'Hitam Pekat'] : ['Jernih', 'Keruh', 'Berwarna'], 'sensory'), select('foreignMatters', 'Foreign matters', ['Tidak ada kontaminasi', 'Ada kontaminasi'], 'sensory'), select('packagingLabel', 'Packaging / label', ['Kemasan & label tidak rusak', 'Kemasan rusak / Segel terbuka'], 'sensory')]
  if (profile.value === 'PAC_PA') return [...sensory, number('ph', 'pH'), number('density', 'Density (g/mL)'), number('aluminaContent', 'Alumina (%) — information')]
  if (profile.value === 'RAPID_KLEN_PA') return [...sensory, number(Object.hasOwn(p, 'alkalinityNa2o') ? 'alkalinityNa2o' : 'alkalinityNa2O', 'Alkalinity Na₂O (%)'), number(Object.hasOwn(p, 'alkalinityNaoh') ? 'alkalinityNaoh' : 'alkalinityNaOH', 'Alkalinity NaOH (%)'), number('ph', 'pH'), number('density', 'Density (g/mL)')]
  return []
})
function originalValue(field) {
  const p = props.record?.parameters || {}
  return field.group ? p[field.group]?.[field.key] ?? (profile.value === 'COAL_PA' ? p[field.key] : undefined) : p[field.key]
}
function optionsFor(field) { const value = originalValue(field); return value && !field.options.includes(value) ? [value, ...field.options] : field.options }
const dirty = computed(() => fields.value.some(field => String(form[field.key] ?? '') !== String(originalValue(field) ?? '')))
const proposal = computed(() => {
  try {
    const next = {}
    for (const field of fields.value) {
      const value = form[field.key]
      if (String(value ?? '') === String(originalValue(field) ?? '')) continue
      if (value === '' || value == null) throw new Error('Measurement cannot be cleared. Enter a factual value or reset.')
      const parsed = field.options ? value : Number(value)
      if (field.group) { next[field.group] ||= {}; next[field.group][field.key] = parsed }
      else next[field.key] = parsed
    }
    return { patch: buildPaCorrectionPatch(profile.value, props.record?.parameters, next), error: '' }
  } catch (error) { return { patch: null, error: error.message } }
})
const validationError = computed(() => proposal.value.error)
const ready = computed(() => dirty.value && !validationError.value && props.preview?.fingerprint && (!legacy.value || acknowledged.value))
function reset() { for (const field of fields.value) form[field.key] = originalValue(field) ?? ''; acknowledged.value = false; emit('dirty', false); emit('invalidate') }
function requestPreview() {
  if (!dirty.value || validationError.value || disabled.value) return
  emit('preview', { targetRecordId: props.record.id, expectedRevision: props.transaction.revision, expectedPaRevision: props.record.revision, parameters: proposal.value.patch })
}
function useCorrection() {
  if (!ready.value || disabled.value) return
  emit('item', { targetModule: 'QC_PRODUCT_ANALYSIS', targetRecordId: props.record.id, fieldName: 'parameters', newValue: proposal.value.patch, expectedRecordRevision: props.record.revision, evaluationFingerprint: props.preview.fingerprint, acknowledgeCurrentSpec: legacy.value && acknowledged.value })
}
watch(() => props.record, reset, { immediate: true })
watch(() => JSON.stringify(form), () => { acknowledged.value = false; emit('dirty', dirty.value); emit('invalidate') }, { flush: 'sync' })
watch(acknowledged, () => { if (!acknowledged.value && legacy.value) emit('invalidate') })
</script>
