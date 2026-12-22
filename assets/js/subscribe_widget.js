'use strict';
var subscribe_data = JSON.parse(document.getElementById('subscribe_data').textContent);
var payload = 'csrf_token=' + subscribe_data.csrf_token;

var subscribe_button = document.getElementById('subscribe');
// The request is sent via XHR (see subscribe/unsubscribe below), so the
// surrounding form must not also submit. An `action="javascript:void(0)"`
// attribute cannot be used for that: the page CSP sets `script-src 'self'`,
// which makes the browser refuse to execute a javascript: URL.
subscribe_button.setAttribute('role', 'button');
subscribe_button.setAttribute('tabindex', '0');

function setButton(action) {
    subscribe_button.setAttribute('data-type', action);
    subscribe_button.onclick = action === 'subscribe' ? subscribe : unsubscribe;
    subscribe_button.onkeydown = function (e) {
        if (e.key === 'Enter' || e.key === ' ') {
            e.preventDefault();
            if (action === 'subscribe') subscribe(); else unsubscribe();
        }
    };
}

function subscribe(event) {
    if (event && event.preventDefault) event.preventDefault();
    setButton('unsubscribe');
    subscribe_button.innerHTML = '<b>' + subscribe_data.unsubscribe_text + ' | ' + subscribe_data.sub_count_text + '</b>';

    var url = '/subscription_ajax?action=create_subscription_to_channel&redirect=false' +
        '&c=' + subscribe_data.ucid;

    helpers.xhr('POST', url, {payload: payload, retries: 5, entity_name: 'subscribe request'}, {
        onNon200: function (xhr) {
            setButton('subscribe');
            subscribe_button.innerHTML = subscribe_data.subscribe_text + ' | ' + subscribe_data.sub_count_text;
        }
    });
    refreshSidebarSubscriptions();
}

function unsubscribe(event) {
    if (event && event.preventDefault) event.preventDefault();
    setButton('subscribe');
    subscribe_button.innerHTML = '<b>' + subscribe_data.subscribe_text + ' | ' + subscribe_data.sub_count_text + '</b>';

    var url = '/subscription_ajax?action=remove_subscriptions&redirect=false' +
        '&c=' + subscribe_data.ucid;

    helpers.xhr('POST', url, {payload: payload, retries: 5, entity_name: 'unsubscribe request'}, {
        onNon200: function (xhr) {
            setButton('unsubscribe');
            subscribe_button.innerHTML = subscribe_data.unsubscribe_text + ' | ' + subscribe_data.sub_count_text;
        }
    });
    refreshSidebarSubscriptions();
}

// Keep the sidebar in sync without a full page reload. Only defined when the
// sidebar is present on the current page.
function refreshSidebarSubscriptions() {
    var list = document.getElementById('sidebar-subscriptions');
    if (!list) return;
    try {
        fetch('/api/v1/auth/subscriptions', {credentials: 'same-origin'})
            .then(function (r) { return r.json(); })
            .then(function (data) { renderSidebarSubscriptions(list, data); })
            .catch(function () { /* sidebar stays as-is */ });
    } catch (e) { /* older browsers */ }
}

setButton(subscribe_button.getAttribute('data-type') === 'subscribe' ? 'subscribe' : 'unsubscribe');

// Ask the sidebar which subscriptions are visible so unsubscribing a channel
// that is not listed still leaves the list in a consistent state.
function renderSidebarSubscriptions(list, data) {
    var ucid = subscribe_data.ucid;
    var existing = list.querySelector('a[data-ucid="' + ucid + '"]');
    var subscribed = subscribe_button.getAttribute('data-type') === 'unsubscribe';

    if (!subscribed && existing) {
        existing.closest('.sidebar-item').remove();
    } else if (subscribed && !existing) {
        // Full reload keeps ordering and the show more/less state consistent.
        window.location.reload();
    }
}