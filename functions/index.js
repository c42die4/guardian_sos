const {onDocumentCreated, onDocumentUpdated} = require("firebase-functions/v2/firestore");
const {onSchedule} = require("firebase-functions/v2/scheduler");
const {onRequest} = require("firebase-functions/v2/https");
const admin = require("firebase-admin");
const crypto = require("crypto");

admin.initializeApp();

// ─────────────────────────────────────────────────────────────────
// v1.22 NEARBY HELPERS
// People in ANY company can switch on "Help people nearby" in the app.
// Their device doc then carries:
//   helpNearby: true
//   helpTypes: ["EMERGENCY", "BREAKDOWN", "LOST", "OTHER"] (any subset)
//   helpRadiusKm: 2 | 5 | 10 | 25 | 50
//   helpLat / helpLng: rough location (rounded to ~1 km)
//   helpSeenAt: when that rough location was last updated
// When an alert is created, helpers outside the alert's own company
// (that company is already notified separately) get a push if the
// alert type matches and they are within their chosen distance.
// The push carries NO exact location - the helper only gets that
// after tapping "I'm coming" in the app.
// ─────────────────────────────────────────────────────────────────
const NEARBY_MAX_AGE_HOURS = 12;

// v1.23 MULTIPLE GROUPS: an alert may be sent to several groups.
// alert.companyIds lists them (always including alert.companyId);
// older alerts only have companyId.
function alertTargets(alert) {
  const ids = Array.isArray(alert.companyIds) ? alert.companyIds.filter((c) => typeof c === "string" && c) : [];
  if (alert.companyId && !ids.includes(alert.companyId)) ids.unshift(alert.companyId);
  return ids.slice(0, 30); // Firestore "in" limit
}

// v1.23.1: a device belongs to a group if it is its MAIN group (companyId)
// or one of its EXTRA groups (extraCompanyIds, joined via "My groups").
async function devicesInGroups(groupIds) {
  if (groupIds.length === 0) return [];
  const col = admin.firestore().collection("devices");
  const [mainSnap, extraSnap] = await Promise.all([
    col.where("companyId", "in", groupIds).get(),
    col.where("extraCompanyIds", "array-contains-any", groupIds).get(),
  ]);
  const byId = new Map();
  mainSnap.docs.forEach((d) => byId.set(d.id, d));
  extraSnap.docs.forEach((d) => byId.set(d.id, d));
  return [...byId.values()];
}

// v1.23.1: true if this device is already in one of the alert's groups.
function inAlertGroups(device, alert) {
  const targets = alertTargets(alert);
  if (targets.includes(device.companyId)) return true;
  const extras = Array.isArray(device.extraCompanyIds) ? device.extraCompanyIds : [];
  return extras.some((g) => targets.includes(g));
}

// v1.23.1: remove notification tokens that FCM says are dead (app
// reinstalled, data cleared, phone reset) so they stop failing.
async function removeDeadTokens(response, tokenDeviceIds) {
  const dead = [];
  response.responses.forEach((resp, i) => {
    const code = resp.error && resp.error.code;
    if (code === "messaging/registration-token-not-registered" ||
        code === "messaging/invalid-registration-token") {
      dead.push(tokenDeviceIds[i]);
    }
  });
  await Promise.all(dead.map((id) =>
    admin.firestore().collection("devices").doc(id)
        .update({fcmToken: admin.firestore.FieldValue.delete()})
        .catch((e) => console.error(`Could not clear token for ${id}:`, e))));
  if (dead.length) console.log(`Removed dead tokens: ${dead.join(",")}`);
}

function helpCategory(helpType) {
  switch (helpType) {
    case "SOS":
    case "CRASH":
    case "MEDICAL":
      return "EMERGENCY";
    case "BREAKDOWN":
    case "FUEL":
      return "BREAKDOWN";
    case "LOST":
      return "LOST";
    default:
      return "OTHER";
  }
}

function haversineKm(lat1, lng1, lat2, lng2) {
  const toRad = (d) => d * Math.PI / 180;
  const dLat = toRad(lat2 - lat1);
  const dLng = toRad(lng2 - lng1);
  const a = Math.sin(dLat / 2) ** 2 +
      Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLng / 2) ** 2;
  return 6371 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

async function notifyNearbyHelpers(alertId, alert, title, isUrgent) {
  const lat = Number(alert.lat) || 0;
  const lng = Number(alert.lng) || 0;
  if (lat === 0 && lng === 0) {
    console.log("Nearby: alert has no location, skipping");
    return;
  }
  const category = helpCategory(alert.helpType || "SOS");
  const cutoffMs = Date.now() - NEARBY_MAX_AGE_HOURS * 60 * 60 * 1000;
  const firstName = String(alert.userName || "Someone").trim().split(/\s+/)[0];

  const helpersSnap = await admin.firestore()
      .collection("devices")
      .where("helpNearby", "==", true)
      .get();

  const tokens = [];
  const ids = [];
  const distances = [];
  helpersSnap.forEach((doc) => {
    const d = doc.data();
    if (!d.fcmToken) return;
    if (doc.id === alert.deviceId) return; // the person in trouble
    if (inAlertGroups(d, alert)) return; // already notified via their group
    const types = Array.isArray(d.helpTypes) ? d.helpTypes : ["EMERGENCY"];
    if (!types.includes(category)) return;
    const seen = d.helpSeenAt && d.helpSeenAt.toMillis ? d.helpSeenAt.toMillis() : 0;
    if (seen < cutoffMs) return; // location too old to trust
    const hLat = Number(d.helpLat);
    const hLng = Number(d.helpLng);
    if (!hLat && !hLng) return;
    const radius = Number(d.helpRadiusKm) || 10;
    const km = haversineKm(lat, lng, hLat, hLng);
    if (km > radius) return;
    tokens.push(d.fcmToken);
    ids.push(doc.id);
    distances.push(km);
  });

  if (tokens.length === 0) {
    console.log("Nearby: no matching helpers");
    return;
  }

  console.log(`Nearby: notifying ${tokens.length} helpers for alert ${alertId}`);

  // Send one message per helper so each sees their own distance.
  const sends = tokens.map((token, i) => {
    const km = distances[i];
    const kmText = km < 1 ? "under 1 km" : `${Math.round(km)} km`;
    return admin.messaging().send({
      notification: {
        title: `NEARBY: ${title.replace(/ — .*$/, "")}`,
        body: `${firstName} needs help, ${kmText} from you. Can you help?`,
      },
      data: {
        kind: "NEARBY",
        alertId: alertId,
        helpType: String(alert.helpType || "SOS"),
        firstName: firstName,
        distanceKm: km.toFixed(1),
      },
      android: {
        priority: "high",
        notification: {
          channelId: "sos_alerts",
          priority: isUrgent ? "max" : "high",
          ...(isUrgent ? {sound: "siren", defaultSound: false} : {defaultSound: true}),
        },
      },
      token: token,
    }).catch((err) => {
      console.error(`Nearby FCM failed for ${ids[i]}: ${err && err.code}`);
    });
  });
  await Promise.all(sends);

  // Keep a record on the alert of how many nearby helpers were asked.
  await admin.firestore().collection("alerts").doc(alertId)
      .update({nearbyHelpersNotified: tokens.length})
      .catch(() => {});
}

// ─────────────────────────────────────────────────────────────────
// Triggered when a new alert is created in Firestore
// Sends FCM push notification to all devices in the same company
// ─────────────────────────────────────────────────────────────────
exports.onAlertCreated = onDocumentCreated("alerts/{alertId}", async (event) => {
  const snap = event.data;
  if (!snap) return;

  const alert = snap.data();
  const companyId = alert.companyId;
  const userName = alert.userName || "Rider";
  const helpType = alert.helpType || "SOS";
  const lat = alert.lat || 0;
  const lng = alert.lng || 0;
  const customMessage = alert.customMessage || "";
  const isUrgent = helpType === "SOS" || helpType === "CRASH";

  if (!companyId) {
    console.log("No companyId on alert, skipping");
    return;
  }

  // Build notification title and body
  let title;
  let body;
  switch (helpType) {
    case "CRASH":
      title = `CRASH DETECTED — ${userName}`;
      body = "May be injured. Open app to respond.";
      break;
    case "LOST":
      title = `RIDER LOST — ${userName}`;
      body = "Needs directions. Open app to respond.";
      break;
    case "FUEL":
      title = `FUEL REQUEST — ${userName}`;
      body = "Has run out of fuel. Open app to respond.";
      break;
    case "BREAKDOWN":
      title = `BREAKDOWN — ${userName}`;
      body = "Needs mechanical help. Open app to respond.";
      break;
    case "MEDICAL":
      title = `MEDICAL EMERGENCY — ${userName}`;
      body = "Needs medical help. Open app to respond.";
      break;
    case "OTHER":
      title = `HELP NEEDED \u2014 ${userName}`;
      body = customMessage || "Needs assistance. Open app to respond.";
      break;
    default:
      title = `EMERGENCY SOS — ${userName}`;
      body = "Needs urgent help. Open app to respond.";
  }

  const mapsLink = `https://www.google.com/maps?q=${lat},${lng}`;

  // Get all devices in every group this alert was sent to (v1.23)
  const targetGroups = alertTargets(alert);
  const deviceDocs = await devicesInGroups(targetGroups);

  // Collect FCM tokens (no duplicates, never the sender)
  const tokens = [];
  const tokenDeviceIds = [];
  deviceDocs.forEach((doc) => {
    if (doc.id === alert.deviceId) return;
    const token = doc.data().fcmToken;
    if (token && !tokens.includes(token)) {
      tokens.push(token);
      tokenDeviceIds.push(doc.id);
    }
  });

  // v1.22: also alert opted-in helpers nearby who are NOT in this company.
  // Runs even if the company itself has no devices with tokens.
  try {
    await notifyNearbyHelpers(event.params.alertId, alert, title, isUrgent);
  } catch (e) {
    console.error("Nearby helpers error:", e);
  }

  if (tokens.length === 0) {
    console.log("No FCM tokens found for company:", companyId);
    return;
  }

  console.log(`Sending FCM to ${tokens.length} devices for ${targetGroups.join(",")}`);

  // Send to all devices
  const message = {
    notification: {
      title: title,
      body: body,
    },
    data: {
      alertId: event.params.alertId,
      companyId: companyId,
      lat: lat.toString(),
      lng: lng.toString(),
      mapsLink: mapsLink,
      helpType: helpType,
      userName: userName,
    },
    android: {
      priority: "high",
      notification: {
        channelId: "sos_alerts",
        priority: isUrgent ? "max" : "high",
        ...(isUrgent ? {sound: "siren", defaultSound: false} : {defaultSound: true}),
      },
    },
    tokens: tokens,
  };

  try {
    const response = await admin.messaging().sendEachForMulticast(message);
    console.log(`FCM sent: ${response.successCount} success, ${response.failureCount} failures`);
    response.responses.forEach((resp, i) => {
      if (!resp.success) {
        console.error(`FCM failed for device ${tokenDeviceIds[i]}: ${resp.error && resp.error.code} - ${resp.error && resp.error.message}`);
      }
    });
    await removeDeadTokens(response, tokenDeviceIds);
  } catch (error) {
    console.error("FCM send error:", error);
  }
});

// ─────────────────────────────────────────────────────────────────
// Clean up old notifications every hour
// ─────────────────────────────────────────────────────────────────
exports.onAlertUpdated = onDocumentUpdated("alerts/{alertId}", async (event) => {
  const before = event.data.before.data();
  const after = event.data.after.data();
  if (!before || !after) return;

  const companyId = after.companyId;
  if (!companyId) {
    console.log("No companyId on updated alert, skipping");
    return;
  }

  let title = null;
  let body = null;
  let excludeDeviceId = null;

  if (before.status !== "RESOLVED" && after.status === "RESOLVED") {
    title = "Alert Update";
    body = `Alert resolved by ${after.resolvedBy || "an officer"}.`;
    excludeDeviceId = after.resolvedByDeviceId || null;
  } else if (before.status === "ACTIVE" && after.status === "CANCELLED") {
    // v1.23: clear "false alarm" message when the person cancels
    const who = after.userName || "The person";
    title = `${who} cancelled the alert`;
    body = `${who} says they are OK. No response needed.`;
    excludeDeviceId = after.deviceId || null;
  } else {
    const beforeResponders = before.responders || [];
    const afterResponders = after.responders || [];
    if (afterResponders.length > beforeResponders.length) {
      const beforeIds = new Set(beforeResponders.map((r) => r.deviceId));
      const newResponder = afterResponders.find((r) => !beforeIds.has(r.deviceId));
      if (newResponder) {
        title = "Alert Update";
        body = `${newResponder.name || "Someone"} is responding to the alert.`;
        excludeDeviceId = newResponder.deviceId;
      }
    }
  }

  if (!title) return;

  const deviceDocs = await devicesInGroups(alertTargets(after));

  if (deviceDocs.length === 0) {
    console.log("No devices found for company:", companyId);
    return;
  }

  const tokens = [];
  const tokenDeviceIds = [];
  deviceDocs.forEach((doc) => {
    if (doc.id === excludeDeviceId) return;
    const token = doc.data().fcmToken;
    if (token && !tokens.includes(token)) {
      tokens.push(token);
      tokenDeviceIds.push(doc.id);
    }
  });

  if (tokens.length === 0) {
    console.log("No FCM tokens to notify for update:", companyId);
    return;
  }

  console.log(`Sending update FCM to ${tokens.length} devices for ${companyId}`);

  const message = {
    notification: {
      title: title,
      body: body,
    },
    data: {
      alertId: event.params.alertId,
      companyId: companyId,
    },
    android: {
      priority: "high",
      notification: {
        channelId: "sos_alerts",
        priority: "high",
      },
    },
    tokens: tokens,
  };

  try {
    const response = await admin.messaging().sendEachForMulticast(message);
    console.log(`Update FCM sent: ${response.successCount} success, ${response.failureCount} failures`);
    response.responses.forEach((resp, i) => {
      if (!resp.success) {
        console.error(`Update FCM failed for device ${tokenDeviceIds[i]}: ${resp.error && resp.error.code} - ${resp.error && resp.error.message}`);
      }
    });
    await removeDeadTokens(response, tokenDeviceIds);
  } catch (error) {
    console.error("Update FCM send error:", error);
  }
});

// ─────────────────────────────────────────────────────────────────
// Triggered whenever a new device registers (someone enters a code)
// Sends a push notification to Christo's own admin device so he
// knows the moment someone tries the app, without waiting on
// a message from the client.
// ─────────────────────────────────────────────────────────────────
const ADMIN_DEVICE_ID = "178120430561047432";

exports.onDeviceCreated = onDocumentCreated("devices/{deviceId}", async (event) => {
  const snap = event.data;
  if (!snap) return;

  const deviceId = event.params.deviceId;
  if (deviceId === ADMIN_DEVICE_ID) return; // don't notify on your own device

  const device = snap.data();
  const companyId = device.companyId;
  const role = device.role || "unknown";

  // Look up a friendly company name
  let companyName = companyId || "Unknown company";
  if (companyId) {
    try {
      const companyDoc = await admin.firestore().collection("companies").doc(companyId).get();
      if (companyDoc.exists && companyDoc.data().name) {
        companyName = companyDoc.data().name;
      }
    } catch (e) {
      console.error("Failed to look up company name:", e);
    }
  }

  // Get a FRESH token for the admin device (in case it rotated)
  const adminDoc = await admin.firestore().collection("devices").doc(ADMIN_DEVICE_ID).get();
  if (!adminDoc.exists) {
    console.log("Admin device not found, skipping notify");
    return;
  }
  const adminToken = adminDoc.data().fcmToken;
  if (!adminToken) {
    console.log("Admin device has no fcmToken, skipping notify");
    return;
  }

  const message = {
    notification: {
      title: "New registration",
      body: `${companyName} - ${role} joined`,
    },
    data: {
      companyId: companyId || "",
      role: role,
      deviceId: deviceId,
    },
    android: {
      priority: "high",
      notification: {
        channelId: "sos_alerts_silent",
        priority: "high",
      },
    },
    token: adminToken,
  };

  try {
    await admin.messaging().send(message);
    console.log(`Admin notify sent: ${companyName} - ${role}`);
  } catch (error) {
    console.error("Admin notify FCM error:", error);
  }
});

// ─────────────────────────────────────────────────────────────────
// v1.22 DAILY CHECK-IN
// A person (e.g. someone living alone) switches on "Daily check-in"
// and picks a time. Their device doc carries:
//   checkInEnabled: true
//   checkInTime: "10:00"            (South African time)
//   checkInPausedUntil: Timestamp   (optional)
//   checkInLastOkAt: Timestamp      (set by the app: "I'm OK" or opening the app)
// This function runs every 5 minutes and, for each person:
//   1. At their check-in time, if they have not checked in since 04:00
//      today, sends THEM a reminder: "Tap to say you're OK".
//   2. 15 minutes after the reminder, if still nothing, alerts their
//      watchers: officers in their company + linked family members.
//   3. If they check in after watchers were alerted, tells the
//      watchers they are OK.
// Bookkeeping fields written here: checkInReminderDate,
// checkInReminderAt, checkInMissedDate, checkInMissedAt,
// checkInOkNotifiedDate.
// ─────────────────────────────────────────────────────────────────
const CHECKIN_TZ_OFFSET_HOURS = 2; // South Africa (no daylight saving)
const CHECKIN_DAY_START_HOUR = 4; // check-ins after 04:00 count for "today"
const CHECKIN_ESCALATE_MINUTES = 15;

// Returns {dateStr, minutesNow, dayStartMs} for South African local time.
function saLocalNow(nowMs) {
  const local = new Date(nowMs + CHECKIN_TZ_OFFSET_HOURS * 3600 * 1000);
  const y = local.getUTCFullYear();
  const m = String(local.getUTCMonth() + 1).padStart(2, "0");
  const d = String(local.getUTCDate()).padStart(2, "0");
  const minutesNow = local.getUTCHours() * 60 + local.getUTCMinutes();
  const midnightLocalAsUtcMs = Date.UTC(y, local.getUTCMonth(), local.getUTCDate()) -
      CHECKIN_TZ_OFFSET_HOURS * 3600 * 1000;
  const dayStartMs = midnightLocalAsUtcMs + CHECKIN_DAY_START_HOUR * 3600 * 1000;
  return {dateStr: `${y}-${m}-${d}`, minutesNow, dayStartMs};
}

function parseHHMM(s) {
  const m = /^(\d{1,2}):(\d{2})$/.exec(String(s || ""));
  if (!m) return 10 * 60;
  return Math.min(23, Number(m[1])) * 60 + Math.min(59, Number(m[2]));
}

const tsMs = (t) => (t && t.toMillis ? t.toMillis() : 0);

// Officers in the same company + family linked to this person.
async function checkInWatcherTokens(deviceId, d) {
  const db = admin.firestore();
  const tokens = new Map(); // token -> deviceId (dedupe)
  const add = (doc) => {
    const x = doc.data();
    if (doc.id !== deviceId && x.fcmToken && x.removedByMember !== true) {
      tokens.set(x.fcmToken, doc.id);
    }
  };
  if (d.companyId) {
    const officers = await db.collection("devices")
        .where("companyId", "==", d.companyId)
        .where("role", "==", "officer").get();
    officers.forEach(add);
  }
  const family = await db.collection("devices")
      .where("linkedMemberId", "==", deviceId).get();
  family.forEach(add);
  if (d.linkedMemberId) {
    const member = await db.collection("devices").doc(d.linkedMemberId).get();
    if (member.exists) add(member);
  }
  return [...tokens.keys()];
}

async function sendToTokens(tokens, message) {
  if (tokens.length === 0) return 0;
  const res = await admin.messaging().sendEachForMulticast({...message, tokens});
  return res.successCount;
}

exports.checkInMonitor = onSchedule({
  schedule: "every 5 minutes",
  timeZone: "Africa/Johannesburg",
}, async () => {
  const db = admin.firestore();
  const nowMs = Date.now();
  const {dateStr, minutesNow, dayStartMs} = saLocalNow(nowMs);

  const snap = await db.collection("devices")
      .where("checkInEnabled", "==", true).get();
  if (snap.empty) return;

  for (const doc of snap.docs) {
    const d = doc.data();
    try {
      if (tsMs(d.checkInPausedUntil) > nowMs) continue;

      const lastOk = tsMs(d.checkInLastOkAt);
      const okToday = lastOk >= dayStartMs;

      // Get a display name once.
      let name = "Someone";
      const prof = await db.collection("profiles").doc(doc.id).get();
      if (prof.exists && prof.data().name) name = String(prof.data().name);
      const firstName = name.trim().split(/\s+/)[0];

      // 3. Checked in after watchers were alerted -> tell them all is OK.
      if (okToday && d.checkInMissedDate === dateStr &&
          lastOk > tsMs(d.checkInMissedAt) &&
          d.checkInOkNotifiedDate !== dateStr) {
        const tokens = await checkInWatcherTokens(doc.id, d);
        await sendToTokens(tokens, {
          notification: {
            title: `${firstName} has checked in`,
            body: `${firstName} tapped "I'm OK". No action needed.`,
          },
          data: {kind: "CHECKIN_OK", deviceId: doc.id},
          android: {priority: "high", notification: {channelId: "sos_alerts", defaultSound: true}},
        });
        await doc.ref.update({checkInOkNotifiedDate: dateStr});
        continue;
      }

      if (okToday) continue;
      if (minutesNow < parseHHMM(d.checkInTime)) continue;

      // 1. Reminder to the person.
      if (d.checkInReminderDate !== dateStr) {
        if (d.fcmToken) {
          await admin.messaging().send({
            token: d.fcmToken,
            notification: {
              title: "Good morning! Are you OK?",
              body: "Tap here to let your family know you're OK.",
            },
            data: {kind: "CHECKIN_REMINDER"},
            android: {priority: "high", notification: {channelId: "sos_alerts", defaultSound: true}},
          }).catch((e) => console.error("Check-in reminder failed:", e && e.code));
        }
        await doc.ref.update({
          checkInReminderDate: dateStr,
          checkInReminderAt: admin.firestore.Timestamp.fromMillis(nowMs),
        });
        continue;
      }

      // 2. Still nothing 15 minutes after the reminder -> alert watchers.
      const remindedAt = tsMs(d.checkInReminderAt);
      if (d.checkInMissedDate !== dateStr &&
          nowMs - remindedAt >= CHECKIN_ESCALATE_MINUTES * 60 * 1000) {
        const tokens = await checkInWatcherTokens(doc.id, d);
        const sent = await sendToTokens(tokens, {
          notification: {
            title: `${firstName} hasn't checked in today`,
            body: `No "I'm OK" from ${firstName} since the ${d.checkInTime || "10:00"} check-in. Please call to make sure they're OK.`,
          },
          data: {kind: "CHECKIN_MISSED", deviceId: doc.id, name: name},
          android: {
            priority: "high",
            notification: {channelId: "sos_alerts", priority: "max", sound: "siren", defaultSound: false},
          },
        });
        console.log(`Check-in missed for ${doc.id}; alerted ${sent} watchers`);
        await doc.ref.update({
          checkInMissedDate: dateStr,
          checkInMissedAt: admin.firestore.Timestamp.fromMillis(nowMs),
        });
      }
    } catch (e) {
      console.error(`Check-in error for ${doc.id}:`, e);
    }
  }
});

exports.cleanupNotifications = onSchedule("every 60 minutes", async () => {
  const cutoff = new Date(Date.now() - 60 * 60 * 1000);
  const snap = await admin.firestore()
      .collection("notifications")
      .where("delivered", "==", true)
      .where("createdAt", "<", cutoff)
      .get();
  const batch = admin.firestore().batch();
  snap.forEach((doc) => batch.delete(doc.ref));
  await batch.commit();
  console.log(`Cleaned up ${snap.size} old notifications`);
});

// ─────────────────────────────────────────────────────────────────────────────
// PAYFAST ITN (Instant Transaction Notification) - SKELETON ONLY
// Just logs incoming notifications for now. No signature
// verification or Firestore updates yet - deliberately left for
// a dedicated session, since that part is security-sensitive.
// ─────────────────────────────────────────────────────────────────────────────
// Encodes a string exactly the way PHP's urlencode() does, since
// JavaScript's encodeURIComponent leaves ! ' ( ) * ~ unencoded, while
// PHP encodes them. This mismatch is a common cause of PayFast
// signature failures when porting PHP reference code to Node.js.
function phpUrlEncode(str) {
  return encodeURIComponent(str)
      .replace(/%20/g, "+")
      .replace(/[!'()*~]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
}

// Rebuilds PayFast's signature exactly per their documented algorithm:
// https://developers.payfast.co.za/docs#step_2_signature
// 1. Concatenate non-blank fields as key=value&key2=value2... in the
//    ORDER RECEIVED (not alphabetical - that's the separate API format).
// 2. Append &passphrase=... if a passphrase is set.
// 3. MD5 hash the result.
function generatePayfastSignature(data, passphrase) {
  let pfOutput = "";
  for (const key of Object.keys(data)) {
    if (key === "signature") continue;
    const val = data[key];
    if (val !== undefined && val !== null && String(val) !== "") {
      pfOutput += `${key}=${phpUrlEncode(String(val).trim())}&`;
    }
  }
  let getString = pfOutput.slice(0, -1);
  if (passphrase) {
    getString += `&passphrase=${phpUrlEncode(passphrase.trim())}`;
  }
  return crypto.createHash("md5").update(getString).digest("hex");
}

exports.payfastitn = onRequest(async (req, res) => {
  try {
    const receivedSignature = req.body.signature;
    // TODO: move to Firebase secret manager before going live -
    // hardcoded here only for sandbox testing.
    const passphrase = "dOors1024567";
    const expectedSignature = generatePayfastSignature(req.body, passphrase);

    if (receivedSignature !== expectedSignature) {
      console.error("PayFast ITN signature mismatch", {
        received: receivedSignature,
        expected: expectedSignature,
        body: req.body,
      });
      res.status(400).send("Invalid signature");
      return;
    }

    console.log("PayFast ITN verified successfully:", JSON.stringify(req.body));
    // No Firestore updates yet - that's the next step, once signature
    // verification itself has been confirmed working in sandbox.
    res.status(200).send("OK");
  } catch (e) {
    console.error("PayFast ITN error:", e);
    res.status(500).send("Error");
  }
});
