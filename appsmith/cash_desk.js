export default {
  // Money is counted in whole cents. Text that is not an amount in dollars and cents is null.
  cents(text) {
    const match = /^(\d{1,9})(?:\.(\d{1,2}))?$/.exec(String(text ?? '').trim());
    return match ? Number(match[1]) * 100 + Number((match[2] || '').padEnd(2, '0')) : null;
  },
  money(cents) {
    return Math.floor(cents / 100) + '.' + String(cents % 100).padStart(2, '0');
  },
  today() {
    const now = new Date();
    return new Date(now.getTime() - now.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
  },
  due(cash) {
    return cash?.collection === 'due';
  },
  // Unpaid, or paid in a way that an administrator must review: the goods stay here.
  blocker(cash) {
    if (!cash || cash.collection === 'collected') return '';
    return this.due(cash) ? 'Collect and record $' + cash.amount_due + ' in cash first.'
      : 'The cash for this order needs an administrator. Do not hand it over yet.';
  },
  accounting(cash) {
    const refs = cash?.receipt?.erp_references;
    return {
      pending: 'Accounting: waiting to be posted to ERPNext. This does not hold up the delivery.',
      retrying: 'Accounting: not posted yet. It is tried again automatically. Do not collect the cash again.',
      erp_posted: 'Accounting: posted in ERPNext. WooCommerce is updated next.',
      complete: 'Accounting: complete in ERPNext and WooCommerce.',
      needs_administrator: 'Accounting: an administrator must repair it (' + (cash?.receipt?.last_error || 'order status') +
        '). The cash is recorded. Do not collect it again.'
    }[cash?.accounting] + (refs?.payment_entry ? ' ' + [refs.sales_order, refs.sales_invoice, refs.payment_entry].filter(Boolean).join(' · ') : '');
  },
  summary(cash) {
    if (!cash) return '';
    const receipt = cash.receipt;
    if (receipt) {
      const change = receipt.tendered && this.cents(receipt.change_given) > 0
        ? ' (given $' + receipt.tendered + ', change $' + receipt.change_given + ')' : '';
      const when = receipt.occurred_on ? 'received on ' + receipt.occurred_on + ', recorded ' : 'recorded ';
      return (cash.collection === 'collected' ? 'CASH COLLECTED: $' : 'CASH NEEDS REVIEW: $') + receipt.amount + change + ', ' + when +
        new Date(receipt.received_at).toLocaleString() + (receipt.operator ? ' by ' + receipt.operator : '') + '.\n' + this.accounting(cash);
    }
    if (!this.due(cash)) return 'Cash order, not paid. The order is ' + cash.status + '. Do not collect cash for it.';
    return 'CASH DUE: $' + cash.amount_due + ' of $' + cash.total + '. This order is not paid.' +
      (cash.preparation_released ? '' : ' Record the cash to release it for preparation.');
  },
  change(cash) {
    const given = this.cents(inpWooCashAmount.text), due = this.cents(cash?.amount_due);
    return given === null || due === null ? null : given - due;
  },
  preview(cash) {
    if (!this.due(cash)) return '';
    const given = this.cents(inpWooCashAmount.text), change = this.change(cash);
    const lines = ['Order total $' + cash.total + ' · Outstanding $' + cash.amount_due];
    if (change === null) lines.push('Enter the cash that the customer gave you.');
    else if (change < 0) lines.push('Given $' + this.money(given) + ' · $' + this.money(-change) + ' is missing');
    else lines.push('Given $' + this.money(given) + ' · CHANGE DUE $' + this.money(change) + ' · Applied to the order $' + cash.amount_due);
    return lines.join('\n');
  },
  // An earlier day applies to the cash and to the delivery or collection recorded with it.
  earlierIssue() {
    if (!chkWooCashEarlier.isChecked) return '';
    const day = String(inpWooCashDay.text ?? '').trim();
    if (!/^\d{4}-\d{2}-\d{2}$/.test(day) || Number.isNaN(Date.parse(day)) || new Date(day).toISOString().slice(0, 10) !== day) {
      return 'Enter the day it happened as YYYY-MM-DD.';
    }
    return day > this.today() ? 'The day it happened cannot be in the future.' : '';
  },
  occurrence() {
    return chkWooCashEarlier.isChecked && !this.earlierIssue()
      ? {time_precision: 'date_only', occurred_date: String(inpWooCashDay.text).trim()} : {};
  },
  issue(cash) {
    if (!this.due(cash)) return cash?.receipt ? 'The cash is already recorded.' : 'No cash is due for this order.';
    const change = this.change(cash);
    if (change === null) return 'Enter the cash you were given, such as 20.00.';
    if (change < 0) return 'The full amount must be collected. $' + this.money(-change) + ' is missing.';
    if (!chkWooCashReceived.isChecked) return 'Confirm that you have the cash in hand.';
    if (change > 0 && !chkWooCashChange.isChecked) {
      return 'Give $' + this.money(change) + ' change and confirm it. Money above the total cannot be kept, also not as a tip.';
    }
    if (this.earlierIssue()) return this.earlierIssue();
    return chkWooCashEarlier.isChecked && !String(inpWooCashEvidence.text ?? '').trim()
      ? 'Enter how you know that the cash was received on that day.' : '';
  },
  // A sentence for the employee. Database text and SQL stay out of the page.
  problem(error) {
    const text = String(error?.message || error || '');
    const match = /ERROR:\s*([^\n]+)/.exec(text) || /^([^\n]+)/.exec(text);
    const line = (match?.[1] || '').split(/\s(?:Where|Detail|Hint|Position|Call getNextException)\b/)[0].trim();
    return !line || line === 'Error' || line.length > 240 || /PL\/pgSQL|\bSELECT\b|relation|column|function|syntax|constraint|null value|operator does not exist|permission denied|connect|timeout|timed out|datasource|JDBC|SQLSTATE/i.test(line)
      ? 'The step could not be confirmed. Refresh and check the state before you try again. If it happens again, tell an administrator.'
      : line;
  },
  parse(rows) {
    const value = rows?.[0]?.result;
    return typeof value === 'string' ? JSON.parse(value) : value;
  },
  async collect(siteKey, orderId, cash) {
    const issue = this.issue(cash);
    if (issue) {
      showAlert(issue, 'warning');
      return {ok: false};
    }
    const packet = {site_key: siteKey, external_order_id: String(orderId), expected_due: cash.amount_due,
      tendered: this.money(this.cents(inpWooCashAmount.text)), cash_received: true, change_returned: chkWooCashChange.isChecked === true};
    if (chkWooCashEarlier.isChecked) {
      Object.assign(packet, {entry_kind: 'historical', occurred_on: String(inpWooCashDay.text).trim(),
        evidence: String(inpWooCashEvidence.text).trim()});
    }
    let result;
    try {
      result = this.parse(await qWooCashCollect.run({payload: JSON.stringify(packet)}));
      if (typeof result?.ok !== 'boolean') throw new Error('');
    } catch (error) {
      showAlert('Order #' + orderId + ': the cash receipt could not be confirmed. Refresh the order before you try again; do not collect the cash twice.', 'error');
      return {ok: false, unknown: true};
    }
    showAlert('Order #' + orderId + ': ' + result.message, result.ok ? (result.status === 'duplicate' ? 'info' : 'success') : 'error');
    if (result.ok) {
      for (const name of ['inpWooCashAmount', 'chkWooCashReceived', 'chkWooCashChange', 'inpWooCashEvidence']) await resetWidget(name, true);
    }
    return result;
  },
  canResume(cash) {
    return ['needs_administrator', 'retrying'].includes(cash?.accounting) && ['processing', 'completed'].includes(cash?.status);
  },
  async resume(siteKey, orderId) {
    try {
      const result = this.parse(await qWooCashResume.run({payload: JSON.stringify({
        site_key: siteKey, external_order_id: String(orderId), reason: 'Requested on the fulfillment page'})}));
      showAlert('Order #' + orderId + ': ' + (result?.message || 'No answer. Refresh the order.'), result?.ok ? 'success' : 'warning');
      return result;
    } catch (error) {
      showAlert(this.problem(error), 'error');
      return {ok: false};
    }
  }
};
