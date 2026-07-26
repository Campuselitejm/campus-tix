export const SUPABASE_URL = 'https://pmnqnqvvudslifaxzemt.supabase.co';
export const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InBtbnFucXZ2dWRzbGlmYXh6ZW10Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIzNDIwMDksImV4cCI6MjA5NzkxODAwOX0.o870ExdfTSotDXA94s-l7-8IHnBnGBO6O-HaR00t1EM';

const H = {
  'Content-Type': 'application/json',
  'apikey': SUPABASE_ANON_KEY,
  'Authorization': `Bearer ${SUPABASE_ANON_KEY}`,
  'Prefer': 'return=representation',
};

const api = async (method, table, body=null, query='') => {
  const url = `${SUPABASE_URL}/rest/v1/${table}${query}`;
  const res = await fetch(url, { method, headers: H, body: body ? JSON.stringify(body) : undefined });
  if (!res.ok) { const e = await res.text(); throw new Error(`${table}: ${e}`); }
  const t = await res.text(); return t ? JSON.parse(t) : [];
};

// All sale mutation and rep/coordinator-scoped reads go through Postgres
// RPCs (see supabase/migration_sales_refunds_inventory.sql) instead of
// direct table access — the frontend never mutates totals directly, and
// ct_sales itself is no longer readable via plain REST at all.
const rpc = async (fn, params={}) => {
  const url = `${SUPABASE_URL}/rest/v1/rpc/${fn}`;
  const res = await fetch(url, { method:'POST', headers:H, body: JSON.stringify(params) });
  if (!res.ok) { const e = await res.text(); let msg=e; try{msg=JSON.parse(e).message||e;}catch{} throw new Error(msg); }
  const t = await res.text(); return t ? JSON.parse(t) : null;
};

// ─── MAPPERS ─────────────────────────────────────────────────
const cEvent = e => ({ id:e.id, name:e.name, date:e.date, venue:e.venue, promoterName:e.promoter_name, promoterPhone:e.promoter_phone, ticketPrice:Number(e.ticket_price||0), totalTickets:e.total_tickets, commissionRate:Number(e.commission_rate||0.10), status:e.status, amountPaidToPromoter:Number(e.amount_paid_to_promoter||0), createdAt:e.created_at, repsClosedOutAt:e.reps_closed_out_at, repsClosedOutBy:e.reps_closed_out_by, repsClosedOutCount:e.reps_closed_out_count, repsClosedOutSnapshot:e.reps_closed_out_snapshot });
const sEvent = e => ({ ...(e.name&&{name:e.name}), ...(e.date&&{date:e.date}), ...(e.venue&&{venue:e.venue}), ...(e.promoterName!==undefined&&{promoter_name:e.promoterName}), ...(e.promoterPhone!==undefined&&{promoter_phone:e.promoterPhone}), ...(e.ticketPrice!==undefined&&{ticket_price:e.ticketPrice}), ...(e.totalTickets!==undefined&&{total_tickets:e.totalTickets}), ...(e.commissionRate!==undefined&&{commission_rate:e.commissionRate}), ...(e.status&&{status:e.status}), ...(e.amountPaidToPromoter!==undefined&&{amount_paid_to_promoter:e.amountPaidToPromoter}), ...(e.repsClosedOutAt!==undefined&&{reps_closed_out_at:e.repsClosedOutAt}), ...(e.repsClosedOutBy!==undefined&&{reps_closed_out_by:e.repsClosedOutBy}), ...(e.repsClosedOutCount!==undefined&&{reps_closed_out_count:e.repsClosedOutCount}), ...(e.repsClosedOutSnapshot!==undefined&&{reps_closed_out_snapshot:e.repsClosedOutSnapshot}) });
const cCoord = c => ({ id:c.id, coordinatorId:c.coordinator_id, name:c.name, phone:c.phone, email:c.email, password:c.password, commissionRate:Number(c.commission_rate||0), status:c.status, mustChangePassword:c.must_change_password });
const sCoord = c => ({ ...(c.coordinatorId&&{coordinator_id:c.coordinatorId}), ...(c.name&&{name:c.name}), ...(c.phone!==undefined&&{phone:c.phone}), ...(c.email&&{email:c.email}), ...(c.password&&{password:c.password}), ...(c.commissionRate!==undefined&&{commission_rate:c.commissionRate}), ...(c.status&&{status:c.status}), ...(c.mustChangePassword!==undefined&&{must_change_password:c.mustChangePassword}) });
const cRep = r => ({ id:r.id, repId:r.rep_id, name:r.name, phone:r.phone, email:r.email, password:r.password, university:r.university, residentCommuter:r.resident_commuter, address:r.address, ceId:r.ce_id, status:r.status, mustChangePassword:r.must_change_password });
const sRep = r => ({ ...(r.repId&&{rep_id:r.repId}), ...(r.name&&{name:r.name}), ...(r.phone!==undefined&&{phone:r.phone}), ...(r.email&&{email:r.email}), ...(r.password&&{password:r.password}), ...(r.university!==undefined&&{university:r.university}), ...(r.residentCommuter!==undefined&&{resident_commuter:r.residentCommuter}), ...(r.address!==undefined&&{address:r.address}), ...(r.ceId!==undefined&&{ce_id:r.ceId}), ...(r.status&&{status:r.status}), ...(r.mustChangePassword!==undefined&&{must_change_password:r.mustChangePassword}) });
const cInv = i => ({ id:i.id, repId:i.rep_id, repName:i.rep_name, eventId:i.event_id, eventName:i.event_name, ticketTypeId:i.ticket_type_id, ticketTypeName:i.ticket_type_name, ticketPrice:Number(i.ticket_price||0), pointsPerTicket:i.points_per_ticket||10, ticketsAllocated:i.tickets_allocated, ticketsSold:i.tickets_sold, ticketsRemaining:i.tickets_allocated-i.tickets_sold, ticketsReturned:i.tickets_returned||0, cashCollected:Number(i.cash_collected||0), confirmed:i.confirmed, confirmedAt:i.confirmed_at, status:i.status });
const cSale = s => ({ id:s.id, repId:s.rep_id, repName:s.rep_name, eventId:s.event_id, eventName:s.event_name, ticketTypeId:s.ticket_type_id, ticketTypeName:s.ticket_type_name, quantitySold:s.quantity_sold, ticketPrice:Number(s.ticket_price||0), totalValue:Number(s.total_value||0), paymentMethod:s.payment_method, dateSold:s.date_sold, weekNumber:s.week_number, customerName:s.customer_name, customerPhone:s.customer_phone, customerEmail:s.customer_email, repInventoryId:s.rep_inventory_id, status:s.status||'confirmed', editedAt:s.edited_at, editedBy:s.edited_by, refundRequestedAt:s.refund_requested_at, refundReason:s.refund_reason, refundedAt:s.refunded_at, refundReference:s.refund_reference, refundedBy:s.refunded_by, deleted:s.deleted, deletedAt:s.deleted_at, deletedBy:s.deleted_by });
const cCE = c => ({ id:c.id, repId:c.rep_id, repName:c.rep_name, eventId:c.event_id, eventName:c.event_name, pointsPerTicket:c.points_per_ticket, ticketsSold:c.tickets_sold, pointsEarned:c.points_earned, status:c.status, paidAt:c.paid_at, paidBy:c.paid_by, ceId:c.ce_id });
const cCC = c => ({ id:c.id, coordinatorId:c.coordinator_id, coordinatorName:c.coordinator_name, eventId:c.event_id, eventName:c.event_name, commissionRate:Number(c.commission_rate||0), revenueBase:Number(c.revenue_base||0), amountDue:Number(c.amount_due||0), status:c.status, paidAt:c.paid_at, paidBy:c.paid_by });
const cReturn = r => ({ id:r.id, repId:r.rep_id, repName:r.rep_name, eventId:r.event_id, coordinatorId:r.coordinator_id, ticketsReturned:r.tickets_returned, returnedAt:r.returned_at, notes:r.notes, reassignedToRepId:r.reassigned_to_rep_id });


// ─── TICKET TYPES ─────────────────────────────────────────────
const cTT = t => ({ id:t.id, eventId:t.event_id, eventName:t.event_name, name:t.name, price:Number(t.price||0), totalQuantity:t.total_quantity, pointsPerTicket:t.points_per_ticket||10, status:t.status });
const sTT = t => ({ ...(t.eventId&&{event_id:t.eventId}), ...(t.eventName&&{event_name:t.eventName}), ...(t.name&&{name:t.name}), ...(t.price!==undefined&&{price:t.price}), ...(t.totalQuantity!==undefined&&{total_quantity:t.totalQuantity}), ...(t.pointsPerTicket!==undefined&&{points_per_ticket:t.pointsPerTicket}), ...(t.status&&{status:t.status}) });

export const ticketTypesDB = {
  getAll: async () => (await api('GET','ct_ticket_types',null,'?order=price.desc')).map(cTT),
  getByEvent: async eventId => (await api('GET','ct_ticket_types',null,`?event_id=eq.${eventId}&order=price.desc`)).map(cTT),
  getById: async id => { const r=await api('GET','ct_ticket_types',null,`?id=eq.${id}`); return r[0]?cTT(r[0]):null; },
  create: async data => { const r=await api('POST','ct_ticket_types',sTT(data)); return r[0]?cTT(r[0]):null; },
  update: async (id,data) => { const r=await api('PATCH','ct_ticket_types',sTT(data),`?id=eq.${id}`); return r[0]?cTT(r[0]):null; },
  delete: async id => api('DELETE','ct_ticket_types',null,`?id=eq.${id}`),
};

// ─── EVENTS ──────────────────────────────────────────────────
export const eventsDB = {
  getAll: async () => (await api('GET','ct_events',null,'?order=date.desc')).map(cEvent),
  getById: async id => { const r=await api('GET','ct_events',null,`?id=eq.${id}`); return r[0]?cEvent(r[0]):null; },
  getActive: async () => (await api('GET','ct_events',null,'?status=neq.Closed&order=date.asc')).map(cEvent),
  create: async data => { const r=await api('POST','ct_events',sEvent(data)); return r[0]?cEvent(r[0]):null; },
  update: async (id,data) => { const r=await api('PATCH','ct_events',sEvent(data),`?id=eq.${id}`); return r[0]?cEvent(r[0]):null; },
  closeOut: async (id,amountPaid) => {
    const r=await api('PATCH','ct_events',{status:'Closed',amount_paid_to_promoter:amountPaid},`?id=eq.${id}`);
    // Mark all coordinator commissions as Due
    await api('PATCH','ct_coordinator_commissions',{status:'Due'},{},`?event_id=eq.${id}&status=eq.Pending`);
    return r[0]?cEvent(r[0]):null;
  },
};

// ─── COORDINATORS ─────────────────────────────────────────────
export const coordinatorsDB = {
  getAll: async () => (await api('GET','ct_coordinators',null,'?order=name.asc')).map(cCoord),
  getById: async id => { const r=await api('GET','ct_coordinators',null,`?id=eq.${id}`); return r[0]?cCoord(r[0]):null; },
  getByCoordinatorId: async cid => { const r=await api('GET','ct_coordinators',null,`?coordinator_id=eq.${cid}`); return r[0]?cCoord(r[0]):null; },
  create: async data => { const r=await api('POST','ct_coordinators',sCoord(data)); return r[0]?cCoord(r[0]):null; },
  update: async (id,data) => { const r=await api('PATCH','ct_coordinators',sCoord(data),`?id=eq.${id}`); return r[0]?cCoord(r[0]):null; },
  delete: async id => api('DELETE','ct_coordinators',null,`?id=eq.${id}`),
  // Password changes go through authDB (rep_login/coord_login session RPCs)
  // now, not a direct PATCH — see supabase/migration_sales_refunds_inventory.sql.
};

// ─── COORDINATOR EVENTS ───────────────────────────────────────
export const coordEventsDB = {
  getByCoordinator: async cid => (await api('GET','ct_coordinator_events',null,`?coordinator_id=eq.${cid}`)),
  getByEvent: async eid => (await api('GET','ct_coordinator_events',null,`?event_id=eq.${eid}`)),
  assign: async (coordinatorId,eventId) => { const r=await api('POST','ct_coordinator_events',{coordinator_id:coordinatorId,event_id:eventId}); return r[0]||null; },
  unassign: async (coordinatorId,eventId) => api('DELETE','ct_coordinator_events',null,`?coordinator_id=eq.${coordinatorId}&event_id=eq.${eventId}`),
};

// ─── REPS ─────────────────────────────────────────────────────
export const repsDB = {
  getAll: async () => (await api('GET','ct_reps',null,'?order=name.asc')).map(cRep),
  getById: async id => { const r=await api('GET','ct_reps',null,`?id=eq.${id}`); return r[0]?cRep(r[0]):null; },
  getByRepId: async rid => { const r=await api('GET','ct_reps',null,`?rep_id=eq.${rid}`); return r[0]?cRep(r[0]):null; },
  create: async data => { const r=await api('POST','ct_reps',sRep(data)); return r[0]?cRep(r[0]):null; },
  update: async (id,data) => { const r=await api('PATCH','ct_reps',sRep(data),`?id=eq.${id}`); return r[0]?cRep(r[0]):null; },
  delete: async id => api('DELETE','ct_reps',null,`?id=eq.${id}`),
  // Cascades across ct_rep_inventory/ct_sales/ct_ce_points/ct_return_inventory
  // atomically server-side — ct_sales is no longer directly PATCH-able.
  changeRepId: async (dbId, oldRepId, newRepId) => rpc('admin_change_rep_id',{p_rep_db_id:dbId,p_old_rep_id:oldRepId,p_new_rep_id:newRepId}),
  // Password changes go through authDB (rep_login session RPCs) now, not
  // a direct PATCH — see supabase/migration_sales_refunds_inventory.sql.
};

// ─── REP TICKET INVENTORY ─────────────────────────────────────
export const inventoryDB = {
  getAll: async () => (await api('GET','ct_rep_inventory',null,'?order=created_at.desc')).map(cInv),
  getByRep: async repId => (await api('GET','ct_rep_inventory',null,`?rep_id=eq.${repId}&order=created_at.desc`)).map(cInv),
  getByEvent: async eventId => (await api('GET','ct_rep_inventory',null,`?event_id=eq.${eventId}&order=rep_name.asc`)).map(cInv),
  getByRepAndEvent: async (repId,eventId) => { const r=await api('GET','ct_rep_inventory',null,`?rep_id=eq.${repId}&event_id=eq.${eventId}`); return r[0]?cInv(r[0]):null; },
  getActiveForRep: async repId => (await api('GET','ct_rep_inventory',null,`?rep_id=eq.${repId}&confirmed=eq.true&status=eq.Active`)).map(cInv),
  create: async data => { const r=await api('POST','ct_rep_inventory',{rep_id:data.repId,rep_name:data.repName,event_id:data.eventId,event_name:data.eventName,ticket_type_id:data.ticketTypeId||null,ticket_type_name:data.ticketTypeName||null,ticket_price:data.ticketPrice||0,points_per_ticket:data.pointsPerTicket||10,tickets_allocated:data.ticketsAllocated,tickets_sold:0,tickets_returned:0,cash_collected:0,confirmed:false,status:'Active'}); return r[0]?cInv(r[0]):null; },
  confirm: async id => { const r=await api('PATCH','ct_rep_inventory',{confirmed:true,confirmed_at:new Date().toISOString()},`?id=eq.${id}`); return r[0]?cInv(r[0]):null; },
  closeOutRep: async (id) => {
    const inv=await api('GET','ct_rep_inventory',null,`?id=eq.${id}`);
    if(!inv[0])return null;
    const remaining=inv[0].tickets_allocated-inv[0].tickets_sold;
    const r=await api('PATCH','ct_rep_inventory',{status:'Closed',tickets_returned:remaining},`?id=eq.${id}`);
    // Record return inventory
    if(remaining>0){
      await api('POST','ct_return_inventory',{rep_id:inv[0].rep_id,rep_name:inv[0].rep_name,event_id:inv[0].event_id,coordinator_id:null,tickets_returned:remaining,returned_at:new Date().toISOString()});
    }
    // Mark CE points as Due
    const ce=await api('GET','ct_ce_points',null,`?rep_id=eq.${inv[0].rep_id}&event_id=eq.${inv[0].event_id}`);
    if(ce[0])await api('PATCH','ct_ce_points',{status:'Due'},`?id=eq.${ce[0].id}`);
    return r[0]?cInv(r[0]):null;
  },
  reassign: async (fromRepId,toRepId,toRepName,eventId,qty) => {
    const from=await api('GET','ct_rep_inventory',null,`?rep_id=eq.${fromRepId}&event_id=eq.${eventId}`);
    if(!from[0])return null;
    await api('PATCH','ct_rep_inventory',{tickets_returned:from[0].tickets_returned-qty},`?id=eq.${from[0].id}`);
    const to=await api('GET','ct_rep_inventory',null,`?rep_id=eq.${toRepId}&event_id=eq.${eventId}`);
    if(to[0]){
      await api('PATCH','ct_rep_inventory',{tickets_allocated:to[0].tickets_allocated+qty},`?id=eq.${to[0].id}`);
    } else {
      const ev=await eventsDB.getById(eventId);
      await inventoryDB.create({repId:toRepId,repName:toRepName,eventId,eventName:ev?.name||'',ticketTypeId:from[0].ticket_type_id||null,ticketTypeName:from[0].ticket_type_name||null,ticketPrice:Number(from[0].ticket_price||0),pointsPerTicket:from[0].points_per_ticket||10,ticketsAllocated:qty});
    }
    await api('PATCH','ct_return_inventory',{reassigned_to_rep_id:toRepId},{},`?rep_id=eq.${fromRepId}&event_id=eq.${eventId}&reassigned_to_rep_id=is.null`);
  },
};

// ─── AUTH (session-token based — see migration PART 7.1) ───────
// A rep/coordinator session token is a bearer secret minted at login and
// stored in sessionStorage by AuthProvider; it must be passed to every
// rep/coordinator-scoped call below. Without a valid token, the database
// itself refuses to return another rep's sales/customers — this is not
// just a UI-level filter.
export const authDB = {
  repLogin: (repId,password) => rpc('rep_login',{p_rep_id:repId,p_password:password}),
  coordLogin: (coordinatorId,password) => rpc('coord_login',{p_coordinator_id:coordinatorId,p_password:password}),
  repLogout: token => rpc('rep_logout',{p_session_token:token}),
  coordLogout: token => rpc('coord_logout',{p_session_token:token}),
  repChangePassword: (token,current,next) => rpc('rep_change_password',{p_session_token:token,p_current_password:current,p_new_password:next}),
  coordChangePassword: (token,current,next) => rpc('coord_change_password',{p_session_token:token,p_current_password:current,p_new_password:next}),
  repSetPasswordFirstLogin: (token,next) => rpc('rep_set_password_first_login',{p_session_token:token,p_new_password:next}),
  coordSetPasswordFirstLogin: (token,next) => rpc('coord_set_password_first_login',{p_session_token:token,p_new_password:next}),
};

// ─── TICKET SALES ─────────────────────────────────────────────
// Every method here is a Postgres RPC — see
// supabase/migration_sales_refunds_inventory.sql PART 7.3-7.5. ct_sales
// itself is not readable or writable via plain REST any more.
export const salesDB = {
  // Admin views (admin has no session token today — see migration notes;
  // this is the same access level admin already had via raw REST).
  getAll: async () => (await rpc('get_all_sales_admin')).map(cSale),
  getDeleted: async () => (await rpc('get_deleted_sales_admin')).map(cSale),

  // Rep: only ever their own sales/customers, enforced by the database.
  getByRep: async repToken => (await rpc('get_my_sales',{p_session_token:repToken})).map(cSale),
  logSale: async (repToken,{repInventoryId,quantity,paymentMethod,customerName,customerPhone,customerEmail}) =>
    rpc('log_sale',{p_session_token:repToken,p_rep_inventory_id:repInventoryId,p_quantity:quantity,p_payment_method:paymentMethod,p_customer_name:customerName||null,p_customer_phone:customerPhone||null,p_customer_email:customerEmail||null}),
  editSale: async (repToken,saleId,{customerName,customerPhone,customerEmail,paymentMethod,repInventoryId,quantity,totalValue}={}) =>
    rpc('edit_sale',{p_session_token:repToken,p_sale_id:saleId,p_customer_name:customerName??null,p_customer_phone:customerPhone??null,p_customer_email:customerEmail??null,p_payment_method:paymentMethod??null,p_rep_inventory_id:repInventoryId??null,p_quantity:quantity??null,p_total_value:totalValue??null}),
  softDelete: async (repToken,saleId) => rpc('soft_delete_sale',{p_session_token:repToken,p_sale_id:saleId}),
  requestRefund: async (repToken,saleId,reason) => rpc('request_refund',{p_session_token:repToken,p_sale_id:saleId,p_reason:reason||null}),

  // Coordinator: only sales for events they're assigned to.
  getForCoordinatorEvent: async (coordToken,eventId) => (await rpc('get_event_sales_for_coordinator',{p_session_token:coordToken,p_event_id:eventId})).map(cSale),

  // Admin edit/delete — no session concept for admin today (see chat/SQL
  // notes); same trust level admin already had, now at least audited.
  editSaleAdmin: async (actorName,saleId,{customerName,customerPhone,customerEmail,paymentMethod,repInventoryId,quantity,totalValue}={}) =>
    rpc('edit_sale_admin',{p_actor_name:actorName,p_sale_id:saleId,p_customer_name:customerName??null,p_customer_phone:customerPhone??null,p_customer_email:customerEmail??null,p_payment_method:paymentMethod??null,p_rep_inventory_id:repInventoryId??null,p_quantity:quantity??null,p_total_value:totalValue??null}),
  softDeleteAdmin: async (actorName,saleId) => rpc('soft_delete_sale_admin',{p_actor_name:actorName,p_sale_id:saleId}),

  // Refund / cancel — actorRole is 'admin' or 'coordinator'.
  completeRefund: async (actorRole,{coordToken,actorName,saleId,refundReference,refundReason}) =>
    rpc('complete_refund',{p_actor_role:actorRole,p_session_token:coordToken||null,p_actor_name:actorName||null,p_sale_id:saleId,p_refund_reference:refundReference,p_refund_reason:refundReason||null}),
  cancelSale: async (actorRole,{coordToken,actorName,saleId,reason}) =>
    rpc('cancel_sale',{p_actor_role:actorRole,p_session_token:coordToken||null,p_actor_name:actorName||null,p_sale_id:saleId,p_reason:reason||null}),

  getSummary: async eventId => rpc('get_sales_summary',{p_event_id:eventId||null}),
};

// ─── CE POINTS ────────────────────────────────────────────────
export const cePointsDB = {
  getAll: async () => (await api('GET','ct_ce_points',null,'?order=created_at.desc')).map(cCE),
  getByRep: async repId => (await api('GET','ct_ce_points',null,`?rep_id=eq.${repId}&order=created_at.desc`)).map(cCE),
  getByEvent: async eventId => (await api('GET','ct_ce_points',null,`?event_id=eq.${eventId}&order=rep_name.asc`)).map(cCE),
  getOrCreate: async (repId,repName,eventId,eventName,pointsPerTicket,ceId,ticketTypeId,ticketTypeName) => {
    const q=ticketTypeId?`?rep_id=eq.${repId}&event_id=eq.${eventId}&ticket_type_id=eq.${ticketTypeId}`:`?rep_id=eq.${repId}&event_id=eq.${eventId}&ticket_type_id=is.null`;
    const ex=await api('GET','ct_ce_points',null,q);
    if(ex[0])return cCE(ex[0]);
    const r=await api('POST','ct_ce_points',{rep_id:repId,rep_name:repName,event_id:eventId,event_name:eventName,ticket_type_id:ticketTypeId||null,ticket_type_name:ticketTypeName||null,points_per_ticket:pointsPerTicket,tickets_sold:0,points_earned:0,status:'Pending',ce_id:ceId});
    return r[0]?cCE(r[0]):null;
  },
  addSale: async (repId,eventId,eventName,qty,ppt,repName,ceId,ticketTypeId,ticketTypeName) => {
    const q=ticketTypeId?`?rep_id=eq.${repId}&event_id=eq.${eventId}&ticket_type_id=eq.${ticketTypeId}`:`?rep_id=eq.${repId}&event_id=eq.${eventId}&ticket_type_id=is.null`;
    const ex=await api('GET','ct_ce_points',null,q);
    if(ex[0]){
      const newSold=ex[0].tickets_sold+qty;
      const r=await api('PATCH','ct_ce_points',{tickets_sold:newSold,points_earned:newSold*ex[0].points_per_ticket},`?id=eq.${ex[0].id}`);
      return r[0]?cCE(r[0]):null;
    } else {
      return cePointsDB.getOrCreate(repId,repName,eventId,eventName,ppt,ceId,ticketTypeId,ticketTypeName);
    }
  },
  markPaid: async (id,paidBy) => { const r=await api('PATCH','ct_ce_points',{status:'Paid',paid_at:new Date().toISOString(),paid_by:paidBy},`?id=eq.${id}`); return r[0]?cCE(r[0]):null; },
  markDue: async (repId,eventId) => { const r=await api('PATCH','ct_ce_points',{status:'Due'},`?rep_id=eq.${repId}&event_id=eq.${eventId}`); return r[0]?cCE(r[0]):null; },
};

// ─── COORDINATOR COMMISSIONS ──────────────────────────────────
export const coordCommissionsDB = {
  getAll: async () => (await api('GET','ct_coordinator_commissions',null,'?order=created_at.desc')).map(cCC),
  getByCoordinator: async cid => (await api('GET','ct_coordinator_commissions',null,`?coordinator_id=eq.${cid}&order=created_at.desc`)).map(cCC),
  getByEvent: async eid => (await api('GET','ct_coordinator_commissions',null,`?event_id=eq.${eid}&order=coordinator_name.asc`)).map(cCC),
  getOrCreate: async (coordinatorId,coordinatorName,eventId,eventName,commissionRate) => {
    const ex=await api('GET','ct_coordinator_commissions',null,`?coordinator_id=eq.${coordinatorId}&event_id=eq.${eventId}`);
    if(ex[0])return cCC(ex[0]);
    const r=await api('POST','ct_coordinator_commissions',{coordinator_id:coordinatorId,coordinator_name:coordinatorName,event_id:eventId,event_name:eventName,commission_rate:commissionRate,revenue_base:0,amount_due:0,status:'Pending'});
    return r[0]?cCC(r[0]):null;
  },
  updateRevenue: async (eventId) => {
    const sales=await salesDB.getByEvent(eventId);
    const ev=await eventsDB.getById(eventId);
    if(!ev)return;
    const grossRevenue=sales.reduce((s,x)=>s+x.totalValue,0);
    const campusTixCut=grossRevenue*ev.commissionRate;
    const coords=await coordCommissionsDB.getByEvent(eventId);
    for(const cc of coords){
      const amount=campusTixCut*cc.commissionRate;
      await api('PATCH','ct_coordinator_commissions',{revenue_base:campusTixCut,amount_due:amount},`?id=eq.${cc.id}`);
    }
  },
  markPaid: async (id,paidBy) => { const r=await api('PATCH','ct_coordinator_commissions',{status:'Paid',paid_at:new Date().toISOString(),paid_by:paidBy},`?id=eq.${id}`); return r[0]?cCC(r[0]):null; },
  markDue: async id => { const r=await api('PATCH','ct_coordinator_commissions',{status:'Due'},`?id=eq.${id}`); return r[0]?cCC(r[0]):null; },
};

// ─── RETURN INVENTORY ─────────────────────────────────────────
export const returnInventoryDB = {
  getByEvent: async eid => (await api('GET','ct_return_inventory',null,`?event_id=eq.${eid}&order=returned_at.desc`)).map(cReturn),
  getAll: async () => (await api('GET','ct_return_inventory',null,'?order=returned_at.desc')).map(cReturn),
};
