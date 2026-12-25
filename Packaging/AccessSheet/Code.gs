// 08FOSE sign-up sheet script.
//
// Lives in the Apps Script project bound to the member spreadsheet. This copy
// is kept in the repo for reference; the live one is whatever is pasted in
// that project. Switching over from the old script: see README.md.
//
// No email address is stored. The Google Form hands each submission straight
// to onFormResponse; the address is used to send the mail and to work out a
// keyed hash, and the response is then deleted. The form must stay unlinked
// from the spreadsheet: a linked sheet would keep every address in its
// version history even after the row is deleted. Setup unlinks it.
//
// Tabs
//   Members   One row per account. Change Status (dropdown) or Memo by hand.
//             To find someone, use the 08FOSE menu > 이메일로 회원 찾기.
//   blocked   Published as CSV for the app. Rewritten by this script from
//             Members: status and Mac IDs. While the old-list switch is on it
//             also carries the plain email hash that 0.9.2 and older look up.
//
// Status
//   Pending    Code sent, not verified yet. Deleted after 7 days.
//   Active     Verified and in use.
//   Rejoined   Same as Active, but the account had withdrawn before.
//   Inactive   Blocked by you. No new codes; the app stops on its next check.
//   Withdrawn  Left from the app's Settings, or every Mac moved to another
//              account (daily cleanup). Deleted after a year.
//
// Each submission carries Email, Device ID and Code:
//   6 characters  Send that code to Email.
//   VERIFIED      The code was entered correctly on Device ID.
//   WITHDRAW      Delete Account from the app's Settings.
//
// Script properties
//   HASH_KEY       Secret key of the member hash. Made once by setup. If it is
//                  lost or changed, no existing member can be recognized.
//   FORM_ID        The sign-up form.
//   OLD_LIST       'on' while 0.9.2 and older must keep working.
//   COPIES_DELETED 'yes' once the old raw responses are gone.
//   req:<member>:<Mac>  When that Mac last asked for a code (ms). A VERIFIED
//                  is taken only from a Mac with one of these; it goes once
//                  used, and daily cleanup drops ones older than 7 days.

var MEMBERS = 'Members';
var PUBLIC = 'blocked';
// Must match AccessConfig.directoryMarker in the app.
var DIRECTORY_MARKER = '08FOSE_DIRECTORY';
var HEAD = ['Member', 'Status', 'Devices', 'Last Mail', 'Joined', 'Verified', 'Left', 'Memo', 'Old Hash'];
var C = { member: 0, status: 1, devices: 2, mail: 3, joined: 4, verified: 5, left: 6, memo: 7, oldHash: 8 };
var STATUSES = ['Pending', 'Active', 'Rejoined', 'Inactive', 'Withdrawn'];
var MAX_DEVICES = 5;
var PENDING_DAYS = 7;
// How long a code request lets a VERIFIED in. The app sends VERIFIED right
// after the code is entered (within 5 hours of the request), but a Mac that
// was offline then sends it later, when it can. Kept as long as a Pending
// row lives, so a late notice still lands.
var REQUEST_DAYS = 7;
var WITHDRAWN_DAYS = 365;
var DAY = 24 * 60 * 60 * 1000;
var CODE_SUBJECT = '08FOSE verification code';
var NOTICE_SUBJECT = '08FOSE sign-up';

// MARK: - Submissions

// Installable trigger on the form itself (made by setup).
function onFormResponse(e) {
  var answers = {};
  try {
    e.response.getItemResponses().forEach(function (ir) {
      answers[ir.getItem().getTitle()] = String(ir.getResponse()).trim();
    });
    handle(answers['Email'] || '', answers['Device ID'] || '', (answers['Code'] || '').toUpperCase());
  } finally {
    // Always, even when the mail failed: the address must not stay behind.
    FormApp.openById(prop('FORM_ID')).deleteResponse(e.response.getId());
  }
}

function handle(email, device, code) {
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) || !/^[0-9A-F]{16}$/.test(device)) return;
  withLock(function () {
    if (code === 'VERIFIED') verified(email, device);
    else if (code === 'WITHDRAW') withdraw(email, device);
    else if (/^[A-Z0-9]{6}$/.test(code)) requestCode(email, device, code);
    publish();
  });
}

function requestCode(email, device, code) {
  var m = members();
  var row = findRow(m, email);
  var status = row ? get(m, row, C.status) : '';

  // The app can't look an address up any more, so the owner of the address
  // is told by mail instead.
  if (status === 'Inactive') {
    sendMail(email, NOTICE_SUBJECT, 'This account has been blocked, so no code was sent.\n\n' +
             'If you think this is a mistake, reply to this mail.');
    return;
  }
  if (row && status !== 'Withdrawn') {
    var devices = splitDevices(get(m, row, C.devices));
    if (devices.indexOf(device) < 0 && devices.length >= MAX_DEVICES) {
      sendMail(email, NOTICE_SUBJECT, 'This account is already used on ' + MAX_DEVICES + ' Macs, so no code was sent.\n\n' +
               'To free a place, delete the account in Settings on one of those Macs and sign up again, or reply to this mail.');
      return;
    }
  }

  if (!sendMail(email, CODE_SUBJECT, 'Your 08FOSE verification code is ' + code + '\n\n' +
                'Enter it in the app to continue.')) return;

  if (!row) {
    var values = HEAD.map(function () { return ''; });
    values[C.member] = memberHash(email);
    m.appendRow(values);
    row = m.getLastRow();
    status = 'Withdrawn';   // falls through to Pending below
  }
  // Coming back keeps Left filled, so verifying marks the row Rejoined.
  if (status === 'Withdrawn') set(m, row, C.status, 'Pending');
  if (prop('OLD_LIST') === 'on') set(m, row, C.oldHash, oldHash(email));
  set(m, row, C.mail, new Date());
  rememberRequest(email, device);
}

function verified(email, device) {
  // Only a Mac that asked for a code in the last 7 days can be added, so a
  // forged VERIFIED can't fill someone else's five slots.
  if (!requestedBy(email, device)) return;
  var m = members();
  var row = findRow(m, email);
  if (!row || get(m, row, C.status) === 'Inactive') return;

  var devices = splitDevices(get(m, row, C.devices));
  if (devices.indexOf(device) < 0) {
    if (devices.length >= MAX_DEVICES) return;
    devices.push(device);
  }
  // A Mac belongs to one account: take it off any other row.
  for (var r = m.getLastRow(); r >= 2; r--) {
    if (r === row) continue;
    var list = splitDevices(get(m, r, C.devices));
    var at = list.indexOf(device);
    if (at >= 0) { list.splice(at, 1); set(m, r, C.devices, list.join(', ')); }
  }

  var now = new Date();
  set(m, row, C.devices, devices.join(', '));
  set(m, row, C.status, get(m, row, C.left) !== '' ? 'Rejoined' : 'Active');
  set(m, row, C.verified, now);
  if (get(m, row, C.joined) === '') set(m, row, C.joined, now);
  forgetRequest(email, device);
}

function withdraw(email, device) {
  var m = members();
  var row = findRow(m, email);
  // Only one of the account's own Macs can withdraw it, and a blocked account
  // can't shed its block this way.
  if (!row || get(m, row, C.status) === 'Inactive' ||
      splitDevices(get(m, row, C.devices)).indexOf(device) < 0) return;
  set(m, row, C.status, 'Withdrawn');
  set(m, row, C.devices, '');
  set(m, row, C.oldHash, '');
  set(m, row, C.left, new Date());
}

// Returns true when a mail went out. Same address: at most 5 an hour.
function sendMail(email, subject, body) {
  var cache = CacheService.getScriptCache();
  var key = 'n:' + memberHash(email);
  var count = Number(cache.get(key) || 0);
  if (count >= 5) return false;
  if (MailApp.getRemainingDailyQuota() < 1) { markQuotaFull(); return false; }
  cache.put(key, String(count + 1), 3600);
  MailApp.sendEmail({ to: email, name: '08FOSE', subject: subject, body: body });
  if (MailApp.getRemainingDailyQuota() < 1) markQuotaFull();
  return true;
}

// MARK: - Sheet events

// Simple trigger: a Status or Devices edit by hand reaches the app.
function onEdit(e) {
  if (e && e.range && e.range.getSheet().getName() === MEMBERS) publish();
}

// Installable trigger: deleting or inserting rows doesn't fire onEdit.
function onMembersChange(e) {
  if (e && (e.changeType === 'REMOVE_ROW' || e.changeType === 'INSERT_ROW' ||
            e.changeType === 'OTHER')) publish();
}

function onOpen() {
  SpreadsheetApp.getUi().createMenu('08FOSE')
    .addItem('이메일로 회원 찾기', 'findMember')
    .addSeparator()
    .addItem('1. 새 방식으로 전환', 'setup')
    .addItem('2. 옛 이메일 기록 삭제', 'deleteOldCopies')
    .addItem('3. 옛 버전 지원 종료', 'endOldList')
    .addToUi();
}

function findMember() {
  var ui = SpreadsheetApp.getUi();
  var answer = ui.prompt('이메일로 회원 찾기', '문의한 사람의 이메일 (저장되지 않습니다)', ui.ButtonSet.OK_CANCEL);
  if (answer.getSelectedButton() !== ui.Button.OK) return;
  var m = members();
  var row = findRow(m, answer.getResponseText());
  if (!row) { ui.alert('이 이메일로 가입한 기록이 없습니다.'); return; }
  m.activate();
  m.getRange(row, 1, 1, HEAD.length).activate();
  ui.alert(row + '행: ' + get(m, row, C.status));
}

// MARK: - Daily cleanup

function dailyCleanup() {
  withLock(function () {
    var m = members();
    var now = Date.now();
    for (var r = m.getLastRow(); r >= 2; r--) {
      var status = get(m, r, C.status);
      if (status === 'Pending' && olderThan(m, r, C.mail, PENDING_DAYS, now)) {
        if (get(m, r, C.left) === '') { m.deleteRow(r); continue; }
        // Started to come back but never verified.
        set(m, r, C.status, 'Withdrawn');
        set(m, r, C.oldHash, '');
        status = 'Withdrawn';
      }
      // No Mac left: each one went to another account (or was cleared by
      // hand). Nothing can use the row, so it ends like a withdrawal: coming
      // back with this address starts over and is marked Rejoined. Left a day
      // after the last verification, so a row is never caught mid-change.
      if ((status === 'Active' || status === 'Rejoined') &&
          splitDevices(get(m, r, C.devices)).length === 0 &&
          olderThan(m, r, C.verified, 1, now)) {
        set(m, r, C.status, 'Withdrawn');
        set(m, r, C.oldHash, '');
        set(m, r, C.left, new Date(now));
        status = 'Withdrawn';
      }
      if (status === 'Withdrawn' && olderThan(m, r, C.left, WITHDRAWN_DAYS, now)) m.deleteRow(r);
    }
    forgetOldRequests(now);
    publish();
  });
  // A response whose trigger never ran. The form's old responses are left
  // alone until step 2 has been confirmed by hand.
  if (prop('COPIES_DELETED') === 'yes') {
    var form = FormApp.openById(prop('FORM_ID'));
    form.getResponses().forEach(function (resp) {
      if (Date.now() - resp.getTimestamp().getTime() > DAY / 24) form.deleteResponse(resp.getId());
    });
  }
  trashSentMail();
}

// The mails this script sent carry the address in the owner's Sent folder.
// Only an exact subject in Sent is touched, so replies (Re: ...) stay. Gmail
// empties the trash after 30 days.
function trashSentMail() {
  [CODE_SUBJECT, NOTICE_SUBJECT].forEach(function (subject) {
    GmailApp.search('in:sent older_than:1d subject:"' + subject + '"', 0, 100).forEach(function (thread) {
      thread.getMessages().forEach(function (msg) {
        if (msg.getSubject() === subject && !msg.isInTrash() &&
            msg.getFrom().indexOf(Session.getEffectiveUser().getEmail()) >= 0 &&
            Date.now() - msg.getDate().getTime() > DAY) msg.moveToTrash();
      });
    });
  });
}

// A missing date starts the clock now rather than deleting at once.
function olderThan(m, row, col, days, now) {
  var at = get(m, row, col);
  if (!(at instanceof Date)) { set(m, row, col, new Date(now)); return false; }
  return now - at.getTime() > days * DAY;
}

// MARK: - Switching over (08FOSE menu)

// Step 1. Safe to run again. Replaces emails in Members with the keyed hash,
// unlinks the form from the spreadsheet and sets the triggers.
function setup() {
  var ss = SpreadsheetApp.getActive();
  var props = PropertiesService.getScriptProperties();
  var form = prop('FORM_ID') ? FormApp.openById(prop('FORM_ID')) : FormApp.openByUrl(ss.getFormUrl());

  withLock(function () {
    props.setProperty('FORM_ID', form.getId());
    if (!prop('HASH_KEY')) props.setProperty('HASH_KEY', Utilities.getUuid() + Utilities.getUuid());
    if (!prop('OLD_LIST')) props.setProperty('OLD_LIST', 'on');
    migrate(members());

    ScriptApp.getProjectTriggers().forEach(function (t) { ScriptApp.deleteTrigger(t); });
    ScriptApp.newTrigger('onFormResponse').forForm(form).onFormSubmit().create();
    ScriptApp.newTrigger('onMembersChange').forSpreadsheet(ss).onChange().create();
    ScriptApp.newTrigger('dailyCleanup').timeBased().everyDays(1).atHour(4).create();
    if (ss.getFormUrl()) form.removeDestination();
    publish();
  });
  SpreadsheetApp.getUi().alert('전환했습니다. 앱에서 가입을 한 번 시험한 뒤 2번을 실행하세요.');
}

function migrate(m) {
  if (String(m.getRange(1, 1).getValue()) !== 'Email') return;
  var last = m.getLastRow();
  // Plain text, so a hash that happens to be all digits stays as it is.
  [C.member, C.devices, C.oldHash].forEach(function (c) {
    m.getRange(1, c + 1, m.getMaxRows(), 1).setNumberFormat('@');
  });
  if (last >= 2) {
    var range = m.getRange(2, 1, last - 1, HEAD.length);
    range.setValues(range.getValues().map(function (r) {
      var email = String(r[0]).trim();
      var old = String(r[C.oldHash]).trim() || (email.indexOf('@') > 0 ? oldHash(email) : '');
      var gone = r[C.status] === 'Withdrawn';
      r[C.member] = old ? keyed(old) : '';
      r[C.mail] = '';                       // held the verification code
      if (gone) { r[C.devices] = ''; r[C.oldHash] = ''; } else r[C.oldHash] = old;
      return r;
    }));
  }
  m.getRange(1, 1, 1, HEAD.length).setValues([HEAD]);
}

// Step 2. Deletes every raw response: the form's own and the response tab.
function deleteOldCopies() {
  var ui = SpreadsheetApp.getUi();
  var ss = SpreadsheetApp.getActive();
  if (!prop('HASH_KEY') || ss.getFormUrl()) { ui.alert('1번을 먼저 실행하세요.'); return; }
  var tabs = ss.getSheets().filter(function (s) {
    var name = s.getName();
    if (name === MEMBERS || name === PUBLIC || s.getLastColumn() < 1) return false;
    var head = s.getRange(1, 1, 1, s.getLastColumn()).getValues()[0];
    return head.indexOf('Email') >= 0 && head.indexOf('Device ID') >= 0;
  });
  var names = tabs.map(function (s) { return s.getName(); }).join(', ') || '없음';
  if (ui.alert('옛 이메일 기록 삭제', '되돌릴 수 없습니다.\n\n구글 폼의 모든 응답과 다음 탭을 삭제합니다: ' + names,
               ui.ButtonSet.OK_CANCEL) !== ui.Button.OK) return;
  FormApp.openById(prop('FORM_ID')).deleteAllResponses();
  tabs.forEach(function (s) { ss.deleteSheet(s); });
  PropertiesService.getScriptProperties().setProperty('COPIES_DELETED', 'yes');
  ui.alert('삭제했습니다.');
}

// Step 3. Takes the plain email hash out of the published list. Macs still on
// 0.9.2 or older will be asked to verify again every day, so do this only
// once everyone has updated.
function endOldList() {
  var ui = SpreadsheetApp.getUi();
  if (!prop('HASH_KEY')) { ui.alert('1번을 먼저 실행하세요.'); return; }
  if (ui.alert('옛 버전 지원 종료', '0.9.2 이하 앱은 더 이상 쓸 수 없게 됩니다. 모두 0.9.3 이상으로 업데이트했나요?',
               ui.ButtonSet.OK_CANCEL) !== ui.Button.OK) return;
  withLock(function () {
    PropertiesService.getScriptProperties().setProperty('OLD_LIST', 'off');
    var m = members();
    if (m.getLastRow() >= 2) m.getRange(2, C.oldHash + 1, m.getLastRow() - 1, 1).clearContent();
    publish();
  });
  ui.alert('끝났습니다. 공개 목록에는 이제 상태와 맥 ID만 있습니다.');
}

// MARK: - Published list

// First line: the marker the app looks for, so it can tell the list from an
// empty or broken response. Then one line per account that has a Mac: old
// hash (or "-"), status, Mac IDs separated by spaces. Plus QUOTA_FULL when
// today's mail quota is used up.
function publish() {
  // Until setup has run, column A still holds emails and the old script's
  // list is the right one.
  if (!prop('HASH_KEY')) return;
  var m = members();
  var old = prop('OLD_LIST') === 'on';
  var out = [[DIRECTORY_MARKER, '1', '']];
  var last = m.getLastRow();
  if (last >= 2) {
    m.getRange(2, 1, last - 1, HEAD.length).getValues().forEach(function (r) {
      var status = String(r[C.status]).trim();
      var hash = old ? String(r[C.oldHash]).trim() : '';
      var devices = splitDevices(r[C.devices]);
      if (status === 'Withdrawn' || (!devices.length && !(hash && status === 'Inactive'))) return;
      out.push([hash || '-', status, devices.join(' ')]);
    });
  }
  var props = PropertiesService.getScriptProperties();
  var quota = props.getProperty('quotaFull');
  var today = Utilities.formatDate(new Date(), 'Asia/Seoul', 'yyyy-MM-dd');
  if (quota === today) out.push(['QUOTA_FULL', quota, '']);
  else if (quota) props.deleteProperty('quotaFull');

  var sheet = SpreadsheetApp.getActive().getSheetByName(PUBLIC);
  // Write over the old rows first and only then drop what is left below, so
  // the tab is never empty in between.
  sheet.getRange(1, 1, out.length, 3).setNumberFormat('@').setValues(out);
  var extra = sheet.getLastRow() - out.length;
  if (extra > 0) sheet.getRange(out.length + 1, 1, extra, sheet.getMaxColumns()).clearContent();
}

function markQuotaFull() {
  var today = Utilities.formatDate(new Date(), 'Asia/Seoul', 'yyyy-MM-dd');
  PropertiesService.getScriptProperties().setProperty('quotaFull', today);
}

// MARK: - Helpers

function prop(name) {
  return PropertiesService.getScriptProperties().getProperty(name);
}

function withLock(work) {
  var lock = LockService.getScriptLock();
  lock.waitLock(20000);
  try { work(); } finally { lock.releaseLock(); }
}

function get(m, row, col) { return m.getRange(row, col + 1).getValue(); }
function set(m, row, col, value) { m.getRange(row, col + 1).setValue(value); }

// Code requests live in script properties, not the cache: the cache keeps a
// value at most 6 hours and may drop it sooner, and a VERIFIED that finds no
// request is thrown away, leaving a Mac that thinks it signed up.
function requestKey(email, device) { return 'req:' + memberHash(email) + ':' + device; }

function rememberRequest(email, device) {
  PropertiesService.getScriptProperties().setProperty(requestKey(email, device), String(Date.now()));
}

function requestedBy(email, device) {
  var key = requestKey(email, device);
  var at = Number(prop(key) || 0);
  if (at && Date.now() - at <= REQUEST_DAYS * DAY) return true;
  // Requests made under the previous script, which kept them in the cache.
  return CacheService.getScriptCache().get(key) === '1';
}

function forgetRequest(email, device) {
  PropertiesService.getScriptProperties().deleteProperty(requestKey(email, device));
}

function forgetOldRequests(now) {
  var props = PropertiesService.getScriptProperties();
  var all = props.getProperties();
  Object.keys(all).forEach(function (key) {
    if (key.indexOf('req:') === 0 && now - Number(all[key]) > REQUEST_DAYS * DAY) props.deleteProperty(key);
  });
}

function members() {
  var m = SpreadsheetApp.getActive().getSheetByName(MEMBERS);
  if (!m) throw new Error('Members 탭이 없습니다.');
  return m;
}

function findRow(m, email) {
  var last = m.getLastRow();
  if (last < 2) return 0;
  var hash = memberHash(email);
  var hashes = m.getRange(2, C.member + 1, last - 1, 1).getValues();
  for (var i = 0; i < hashes.length; i++) {
    if (String(hashes[i][0]) === hash) return i + 2;
  }
  return 0;
}

function splitDevices(cell) {
  return String(cell || '').split(/[\s,]+/).filter(function (s) { return s; });
}

// What identifies a member. Built on the old hash so that rows whose address
// was already gone (Withdrawn) could be carried over.
function memberHash(email) { return keyed(oldHash(email)); }

function keyed(value) {
  var key = prop('HASH_KEY');
  if (!key) throw new Error('HASH_KEY가 없습니다. 08FOSE 메뉴의 1번을 실행하세요.');
  return hex(Utilities.computeHmacSha256Signature(value, key), 16);
}

// The unkeyed hash 0.9.2 and older look themselves up by.
function oldHash(email) {
  return hex(Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256,
                                     '08FOSE:' + String(email).trim().toLowerCase(),
                                     Utilities.Charset.UTF_8), 8);
}

function hex(bytes, count) {
  var out = '';
  for (var i = 0; i < count; i++) {
    var b = (bytes[i] + 256) % 256;
    out += (b < 16 ? '0' : '') + b.toString(16);
  }
  return out.toUpperCase();
}
