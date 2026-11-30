const LEGACY_SPEC = 'Historical specification reference unavailable'
const INFORMATION = 'Informational / not evaluated'
const isObject = value => value !== null && typeof value === 'object'
const present = value => value !== undefined && value !== null
const readableKey = key => key.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_-]/g, ' ').replace(/^./, c => c.toUpperCase())
const calorieLabels = { COAL_5600_6000: '5,600–6,000', COAL_GT_6000: '> 6,000' }

/** Display persisted facts against their own frozen specification, never current frontend rules. */
export function formatPaParameters(record) {
  const p = record?.parameters
  if (!isObject(p) || Array.isArray(p)) return []
  const snapshot = record.specSnapshot
  const thresholds = snapshot?.effectiveThresholds || {}
  const rules = snapshot?.sensoryRules || {}
  const profile = snapshot?.profile || record.analysisProfile
  const result = []
  const consumed = new Set(['notes'])
  const get = path => path.split('.').reduce((value, key) => value?.[key], p)
  const addAliases = (key, label, paths, group, expected, test, display = String, informational = false) => {
    const entries = paths.filter(path => present(get(path)) && !isObject(get(path))).map(path => ({ path, value: get(path) }))
    entries.forEach(entry => consumed.add(entry.path))
    const unique = entries.filter((entry, index) => entries.findIndex(other => Object.is(other.value, entry.value)) === index)
    const conflict = unique.length > 1
    for (const entry of unique) {
      const known = !!snapshot && expected !== undefined && !conflict
      result.push({
        key: conflict ? entry.path : key, label, group, source: entry.path, conflict,
        value: display(entry.value),
        specText: conflict ? 'Conflicting stored values — review required' : known ? String(expected) : informational ? INFORMATION : snapshot ? 'Parameter rule unavailable in snapshot' : LEGACY_SPEC,
        isOk: known && test ? test(entry.value) : null,
      })
    }
  }
  const numeric = (key, label, paths, min, max, strict = false) => {
    const hasMin = typeof min === 'number' && Number.isFinite(min)
    const hasMax = typeof max === 'number' && Number.isFinite(max)
    const expected = hasMin && hasMax ? `${min} – ${max}` : hasMin ? `${strict ? '>' : '≥'} ${min}` : hasMax ? `≤ ${max}` : undefined
    addAliases(key, label, paths, 'measurements', expected, value => typeof value === 'number' && Number.isFinite(value) && (!hasMin || (strict ? value > min : value >= min)) && (!hasMax || value <= max))
  }
  addAliases('calorieBand', 'Calorie Target', ['calorieBand', 'targetCalorie'], 'measurements', undefined, null, value => calorieLabels[value] || String(value), true)
  const bands = ['calorieBand', 'targetCalorie'].map(get).filter(present)
  const bandConflict = bands.some(value => value !== bands[0])
  numeric('totalMoisture', 'Total Moisture (%)', ['moisture', 'totalMoisture'], undefined, bandConflict ? undefined : thresholds.calorieBands?.[bands[0]]?.maxTotalMoisturePct)
  numeric('ph', 'pH', ['ph'], thresholds.phMin, thresholds.phMax, profile === 'RAPID_KLEN_PA')
  numeric('density', 'Density (g/mL)', ['density'], thresholds.densityMin, thresholds.densityMax, profile === 'RAPID_KLEN_PA')
  numeric('alkalinityNa2O', 'Alkalinity Na₂O (%)', ['alkalinityNa2O', 'alkalinityNa2o'], thresholds.na2oMin, undefined, true)
  numeric('alkalinityNaOH', 'Alkalinity NaOH (%)', ['alkalinityNaOH', 'alkalinityNaoh'], thresholds.naohMin, undefined, true)
  addAliases('aluminaContent', 'Alumina (%) — informational', ['aluminaContent'], 'measurements', undefined, null, String, true)
  const sensoryFields = [
    ['kondisi', 'Condition', ['visual.kondisi', 'kondisi']],
    ['warna', 'Color', ['visual.warna', 'warna']],
    ['levelRank', 'Coal Rank', ['visual.levelRank', 'levelRank']],
    ['kilap', 'Luster / Gloss', ['visual.kilap', 'kilap']],
    ['bahanPengotor', 'Impurities', ['visual.bahanPengotor', 'bahanPengotor']],
    ['visual', 'Visual Condition', ['sensory.visual']],
    ['foreignMatters', 'Foreign Matters', ['sensory.foreignMatters']],
    ['packagingLabel', 'Packaging & Label', ['sensory.packagingLabel']],
  ]
  for (const [key, label, paths] of sensoryFields) {
    const rule = rules[key]
    const expected = Array.isArray(rule) ? rule.join(' / ') : rule
    addAliases(key, label, paths, 'sensory', expected, value => Array.isArray(rule) ? rule.includes(value) : value === rule)
  }
  const additional = (value, path, label) => {
    if (consumed.has(path)) return
    if (isObject(value) && Object.keys(value).length) {
      for (const [key, child] of Object.entries(value)) additional(child, path ? `${path}.${key}` : key, label ? `${label} · ${readableKey(key)}` : readableKey(key))
      return
    }
    result.push({ key: path, label, value: value == null ? '—' : isObject(value) ? (Array.isArray(value) ? 'Empty list' : 'No details') : String(value), group: 'additional', isOk: null, specText: INFORMATION })
  }
  for (const [key, value] of Object.entries(p)) {
    additional(value, key, key === 'maxAllowedMoisture' ? 'Stored moisture limit (%) — legacy reference' : readableKey(key))
  }
  return result
}
