// Executes the Heat Treatment In/Out JS objects against mocked widgets (#148).
const assert = require('assert');
const fs = require('fs');
const path = require('path');

const load = name => fs.readFileSync(path.join(__dirname, name), 'utf8')
  .replace('export default', '').replace(/;\s*$/, '');

const store = {};
const alerts = [];
const modals = [];
const calls = { resolve: [], create: [], complete: [], correction: [] };
const widget = (props = {}) => Object.assign({
  text: '', selectedOptionValue: '', isChecked: false,
  async setValue(v) { if ('isChecked' in props) this.isChecked = v; else this.text = v; },
  async setSelectedOption(v) { this.selectedOptionValue = v; },
  setText(v) { this.text = v; },
}, props);

let resolved = { treatment: 'Pasteurize', source: 'recipe', mixed: false, components: [] };
let correctionPreview = null;
const items = [
  { nocopk: 1, name: 'CVG Substrate Bag', component_mode: 'single_recipe', default_unit_size_lb: 5 },
  { nocopk: 2, name: 'All-in-One Bag', component_mode: 'multi_recipe', default_unit_size_lb: 5 },
];

const ctx = {
  appsmith: { store, user: { email: 'Operator@Example.test', name: 'Operator' } },
  storeValue: async (k, v) => { store[k] = v; },
  showAlert: (msg, level) => { alerts.push({ msg, level }); },
  showModal: name => modals.push(['show', name]),
  closeModal: name => modals.push(['close', name]),
  qItems: { data: items, run: async () => items },
  qRecipes: { data: [], run: async () => [{ option_value: '11' }] },
  qHeatTreatmentDefault: { run: async params => { calls.resolve.push(params); return [{ result: JSON.stringify(resolved) }]; } },
  qCreateRun: { run: async params => {
    const p = JSON.parse(params.payload);
    calls.create.push(p);
    return [{ result: { run_id: 9, steri_run_id: 'RUN-1', treatment: p.treatment, override: !!p.override_reason, duplicate: calls.create.length > 2 } }];
  } },
  qOpenRuns: { data: [], run: async () => [] },
  qNonFridgeFruitRetLocations: { data: [{ nocopk: 5, name: 'New Lots', active: true }] },
  qCompleteRunMP: { run: async params => {
    const p = JSON.parse(params.payload);
    calls.complete.push(p);
    return [{ result: { lots_created: p.good_count, status: 'Pasteurized', steri_run_id: 'RUN-1', print_queue_id: 3 } }];
  } },
  qCancelRunMP: { run: async () => [] },
  qTreatmentCorrection: { run: async params => {
    const p = JSON.parse(params.payload);
    calls.correction.push(p);
    if (p.action === 'preview') return [{ result: correctionPreview }];
    return [{ result: { applied: true, correction_id: 4, lots_corrected: p.lot_ids.length, corrected_status: p.corrected_status } }];
  } },
  selPlannedItem: widget({ selectedOptionValue: '1' }),
  selPlannedRecipe: widget({ selectedOptionValue: '11' }),
  selProcessType: widget({ selectedOptionValue: '' }),
  inpPlannedCount: widget({ text: '6' }),
  inpPlannedUnitSize: widget({ text: '5' }),
  inpRunNotes: widget(),
  inpOverrideReason: widget(),
  chkConfirmOverride: widget({ isChecked: false }),
  dpStartTime: widget({ selectedDate: '2026-07-01T08:00:00', formattedDate: '2026-07-01' }),
  tblOpenRuns: { selectedRow: {} },
  inpGoodCount: widget(), inpDestroyedCount: widget(), dpEndTime: widget({ selectedDate: null }),
  selSterilizedLocation: widget({ selectedOptionValue: 5 }),
  inpCancelRunReason: widget(),
  modalCancelSterilizerRun: { name: 'modalCancelSterilizerRun' },
  modalTreatmentCorrection: { name: 'modalTreatmentCorrection' },
  inpCorrectionLots: widget(), selCorrectionExpected: widget({ selectedOptionValue: 'Sterilized' }),
  inpCorrectionReason: widget(), inpCorrectionConfirm: widget(),
};
const build = name => Function(...Object.keys(ctx), 'return (' + load(name) + ')')(...Object.values(ctx));
const In = build('heat_treatment_in.js');
const Out = build('heat_treatment_out.js');
ctx.SterilizerIn = In;

(async () => {
  // 1. The configured treatment is shown and preselected; no override needed.
  await In.init();
  assert.deepStrictEqual(calls.resolve.at(-1), { item: 1, recipe: 11, size: 5, component_set: null });
  assert.strictEqual(ctx.selProcessType.selectedOptionValue, 'pasteurize');
  assert.match(In.defaultText(), /Configured treatment: Pasteurize \(recipe default\)/);
  assert.strictEqual(In.isOverride(), false);
  assert.deepStrictEqual(In.validate({ show: false }), []);
  await In.createRun();
  let sent = calls.create.at(-1);
  assert.strictEqual(sent.treatment, 'Pasteurize');
  assert.strictEqual(sent.expected_default, 'Pasteurize');
  assert.strictEqual(sent.override_reason, null);
  assert.strictEqual(sent.confirm_override, false);
  assert.strictEqual(sent.target_temp_c, 74);
  assert.strictEqual(sent.pressure_mode, 'Open');
  assert.strictEqual(sent.start_time, '2026-07-01 08:00:00');
  assert.ok(sent.request_key.startsWith('ht-'));
  assert.ok(!('operator' in sent), 'operator is added server-side from the signed-in user');
  assert.strictEqual(ctx.selProcessType.selectedOptionValue, '', 'form resets without preselecting Sterilize');

  // 2. Choosing a different treatment requires a reason and confirmation.
  ctx.selPlannedItem.selectedOptionValue = '1';
  ctx.selPlannedRecipe.selectedOptionValue = '11';
  ctx.inpPlannedCount.text = '6';
  ctx.inpPlannedUnitSize.text = '5';
  await In.loadDefault();
  await ctx.selProcessType.setSelectedOption('sterilize');
  assert.strictEqual(In.isOverride(), true);
  assert.match(In.overrideIssue(), /Record why/);
  assert.strictEqual(In.canCreateRun(), false);
  ctx.inpOverrideReason.text = 'Contamination trial';
  assert.match(In.overrideIssue(), /Confirm/);
  ctx.chkConfirmOverride.isChecked = true;
  assert.strictEqual(In.overrideIssue(), '');
  await In.createRun();
  sent = calls.create.at(-1);
  assert.strictEqual(sent.treatment, 'Sterilize');
  assert.strictEqual(sent.override_reason, 'Contamination trial');
  assert.strictEqual(sent.confirm_override, true);
  assert.strictEqual(sent.target_temp_c, 121);

  // 3. Mixed component recipes are never silently resolved.
  resolved = { treatment: null, source: 'unresolved_mixed', mixed: true,
    components: [{ recipe_name: 'Grain', treatment: 'Sterilize' }, { recipe_name: 'CVG', treatment: 'Pasteurize' }] };
  ctx.selPlannedItem.selectedOptionValue = '2';
  ctx.selPlannedRecipe.selectedOptionValue = 'A';
  ctx.inpPlannedCount.text = '2';
  ctx.inpPlannedUnitSize.text = '5';
  await In.loadDefault();
  assert.deepStrictEqual(calls.resolve.at(-1), { item: 2, recipe: null, size: 5, component_set: 'A' });
  assert.strictEqual(ctx.selProcessType.selectedOptionValue, '');
  assert.match(In.defaultText(), /Mixed treatments \(Grain: Sterilize; CVG: Pasteurize\)/);
  assert.ok(In.validate({ show: false }).includes('Choose Sterilize or Pasteurize.'));
  await ctx.selProcessType.setSelectedOption('sterilize');
  assert.strictEqual(In.isOverride(), true, 'an explicit choice for a mixed selection is a reasoned override');

  // 4. Material configured as needing no treatment.
  resolved = { treatment: 'None', source: 'item', mixed: false, components: [] };
  await In.loadDefault();
  assert.match(In.defaultText(), /needing no heat treatment/);
  await ctx.selProcessType.setSelectedOption('pasteurize');
  assert.strictEqual(In.isOverride(), true);

  // 5. Completion sends the recorded treatment for stale protection.
  ctx.tblOpenRuns.selectedRow = { nocopk: 9, steri_run_id: 'RUN-1', process_type: 'Pasteurize', planned_count: 3,
    start_time: '2026-07-01T08:00:00', treatment_default: 'Pasteurize' };
  assert.match(Out.runTreatmentText(), /records Pasteurize\. Configured: Pasteurize\. Good units become Pasteurized/);
  ctx.inpGoodCount.text = '2';
  ctx.inpDestroyedCount.text = '1';
  await Out.completeRun();
  assert.deepStrictEqual(calls.complete.at(-1), { run_id: 9, expected_treatment: 'Pasteurize', good_count: 2,
    destroyed_count: 1, end_time: null, location_id: 5 });
  ctx.inpGoodCount.text = '1';
  ctx.inpDestroyedCount.text = '1';
  const before = calls.complete.length;
  await Out.completeRun();
  assert.strictEqual(calls.complete.length, before, 'mismatched counts never reach the database');

  // 6. Correction: preview first, then exact confirmation, reason and matching inputs.
  await Out.openCorrection();
  assert.deepStrictEqual(modals.at(-1), ['show', 'modalTreatmentCorrection']);
  ctx.inpCorrectionLots.text = 'LOT-260622-lkCI\nLOT-260622-abcd, LOT-260622-wxyz';
  assert.deepStrictEqual(Out.parseLotIds(ctx.inpCorrectionLots.text), ['LOT-260622-lkCI', 'LOT-260622-abcd', 'LOT-260622-wxyz']);
  assert.strictEqual(Out.correctionTarget(), 'Pasteurized');
  assert.strictEqual(Out.canApplyCorrection(), false);
  correctionPreview = { eligible: true, expected_status: 'Sterilized', corrected_status: 'Pasteurized',
    confirmation: 'CORRECT 3 LOTS TO PASTEURIZED', state_fingerprint: 'fp1',
    lots: ['LOT-260622-lkCI', 'LOT-260622-abcd', 'LOT-260622-wxyz'].map(code => ({ lot_code: code, eligible: true,
      reason: 'eligible', current_status: 'Sterilized', unit_size: 5, item_name: 'CVG' })) };
  await Out.previewCorrection();
  assert.deepStrictEqual(calls.correction.at(-1), { action: 'preview', lot_ids: ['LOT-260622-lkCI', 'LOT-260622-abcd',
    'LOT-260622-wxyz'], expected_status: 'Sterilized', corrected_status: 'Pasteurized' });
  assert.strictEqual(Out.correctionRows()[0].eligibility, 'Eligible');
  ctx.inpCorrectionReason.text = 'Bags were pasteurized';
  ctx.inpCorrectionConfirm.text = 'CORRECT 3 LOTS';
  assert.strictEqual(Out.canApplyCorrection(), false);
  ctx.inpCorrectionConfirm.text = 'CORRECT 3 LOTS TO PASTEURIZED';
  assert.strictEqual(Out.canApplyCorrection(), true);
  ctx.inpCorrectionLots.text += '\nLOT-260622-new1';
  assert.strictEqual(Out.canApplyCorrection(), false, 'changed lot list requires a new preview');
  ctx.inpCorrectionLots.text = 'LOT-260622-lkCI\nLOT-260622-abcd\nLOT-260622-wxyz';
  const key = store.ht_correction_key;
  await Out.applyCorrection();
  const applied = calls.correction.at(-1);
  assert.strictEqual(applied.action, 'apply');
  assert.strictEqual(applied.state_fingerprint, 'fp1');
  assert.strictEqual(applied.idempotency_key, key);
  assert.strictEqual(applied.confirm, true);
  assert.ok(!('operator' in applied));
  assert.deepStrictEqual(modals.at(-1), ['close', 'modalTreatmentCorrection']);

  // 7. Ineligible preview cannot be applied.
  correctionPreview = { eligible: false, expected_status: 'Sterilized', corrected_status: 'Pasteurized',
    confirmation: 'CORRECT 1 LOTS TO PASTEURIZED', state_fingerprint: 'fp2',
    lots: [{ lot_code: 'LOT-260622-lkCI', eligible: false, reason: 'reserved for an order' }] };
  ctx.inpCorrectionLots.text = 'LOT-260622-lkCI';
  await Out.previewCorrection();
  ctx.inpCorrectionConfirm.text = 'CORRECT 1 LOTS TO PASTEURIZED';
  assert.strictEqual(Out.correctionRows()[0].eligibility, 'Refused: reserved for an order');
  assert.strictEqual(Out.canApplyCorrection(), false);
  assert.match(Out.correctionSummary(), /1 of 1 lots cannot be corrected/);

  // 8. Recipe selector source, as exported: empty until an item is chosen, then
  //    label/value options with unique non-empty values. An empty source keeps
  //    Create Run unavailable with an explanation.
  const exported = JSON.parse(fs.readFileSync(path.join(__dirname, 'MushroomProcess.json'), 'utf8'));
  const walk = w => [w, ...(w.children || []).flatMap(walk)];
  const inPage = exported.pageList.find(p => p.unpublishedPage.name === 'Sterilizer – In');
  const inWidgets = Object.fromEntries(walk(inPage.unpublishedPage.layouts[0].dsl).map(w => [w.widgetName, w]));
  const recipeSelect = inWidgets.selPlannedRecipe;
  const sourceOf = data => Function('qRecipes', 'return (' + recipeSelect.sourceData.replace(/^\{\{|\}\}$/g, '') + ')')({ data });
  assert.deepStrictEqual(sourceOf(undefined), []);
  assert.deepStrictEqual(sourceOf([]), []);
  const populated = sourceOf([
    { option_value: '11', option_label: 'CVG (R-11)', option_kind: 'recipe' },
    { option_value: '12', option_label: 'Rye (R-12)', option_kind: 'recipe' },
  ]);
  assert.deepStrictEqual(populated, [{ label: 'CVG (R-11)', value: '11' }, { label: 'Rye (R-12)', value: '12' }]);
  assert.ok(populated.every(o => recipeSelect.optionLabel in o && recipeSelect.optionValue in o));
  assert.strictEqual(new Set(populated.map(o => o.value)).size, populated.length);
  ctx.selPlannedItem.selectedOptionValue = '1';
  ctx.selPlannedRecipe.selectedOptionValue = '';
  ctx.inpPlannedCount.text = '6';
  ctx.inpPlannedUnitSize.text = '5';
  assert.ok(In.validate({ show: false }).includes('Select a planned recipe for this single-recipe item.'));
  assert.strictEqual(In.canCreateRun(), false);

  // 9. Refresh Lists is an event handler: running it reloads lists and the default.
  const keyBefore = store.ht_request_key;
  store.ster_in_error = 'stale';
  const onClick = inWidgets.btnRefreshIn.onClick.replace(/^\{\{|\}\}$/g, '');
  await Function('SterilizerIn', 'return (' + onClick + ')')(In);
  assert.strictEqual(store.ster_in_error, '', 'refresh re-runs initialisation');
  assert.notStrictEqual(store.ht_request_key, keyBefore);

  console.log('Heat Treatment Appsmith smoke tests passed.');
})().catch(error => { console.error(error); process.exit(1); });
