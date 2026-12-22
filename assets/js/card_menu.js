'use strict';

// The three-dot menu on video cards. Two per-viewer judgements live here:
// hiding a creator from the feed, and flagging a single video as AI-generated.
// Both write to the signed-in account, so the menu only renders when signed in.

(function () {
    var data = document.getElementById('feed_menu_data');
    if (!data) return;

    var feedData;
    try {
        feedData = JSON.parse(data.textContent);
    } catch (e) {
        console.warn('Card menu disabled: could not read feed_menu_data');
        return;
    }

    // An empty token is normal when signed out: the menu then only contains
    // sign-in links, and send() refuses to POST. Only a missing or malformed
    // blob should disable the menu entirely.
    var csrf = feedData.csrf_token || '';

    var strings = feedData.strings || {};
    var hide = strings.hide || 'Stop recommending this creator';
    var unhide = strings.unhide || 'Recommend this creator again';
    var flag = strings.flag || 'Mark as AI';
    var unflag = strings.unflag || 'Remove AI mark';
    var undoLabel = strings.undo || 'Undo';
    var sureLabel = strings.sure || "I'm sure";
    var dismissedAi = strings.dismissedAi || "Won't recommend this video";
    var dismissedCreator = strings.dismissedCreator || "Won't recommend this creator";

    var openMenu = null;

    function closeAll(except) {
        document.querySelectorAll('.card-menu-button[aria-expanded="true"]').forEach(function (button) {
            if (button === except) return;
            button.setAttribute('aria-expanded', 'false');
            var menu = button.parentElement.querySelector('.card-menu');
            if (menu) menu.hidden = true;
        });
    }

    function toggleMenu(button) {
        var menu = button.parentElement.querySelector('.card-menu');
        if (!menu) return;

        var isOpen = button.getAttribute('aria-expanded') === 'true';
        closeAll(button);

        button.setAttribute('aria-expanded', isOpen ? 'false' : 'true');
        menu.hidden = isOpen;
        if (!isOpen) openMenu = menu;
    }

    // Reflects a completed action on the button, so the state is visible without
    // reloading the whole page.
    function applyState(button, action) {
        switch (action) {
        case 'mute_channel':
            button.dataset.muted = 'true';
            break;
        case 'unmute_channel':
            button.dataset.muted = 'false';
            break;
        case 'mark_ai':
            button.dataset.flagged = 'true';
            break;
        case 'unmark_ai':
            button.dataset.flagged = 'false';
            break;
        }

        button.classList.toggle('active', button.dataset.muted === 'true' || button.dataset.flagged === 'true');
        relabelMenu(button);
    }

    // Swaps each item between its set and unset form, so the menu never offers
    // an action that is already in effect.
    function relabelMenu(button) {
        var menu = button.parentElement.querySelector('.card-menu');
        if (!menu) return;

        var muted = button.dataset.muted === 'true';
        var flagged = button.dataset.flagged === 'true';

        var muteItem = menu.querySelector('[data-action="mute_channel"], [data-action="unmute_channel"]');
        if (muteItem) {
            muteItem.dataset.action = muted ? 'unmute_channel' : 'mute_channel';
            var icon = muteItem.querySelector('i');
            if (icon) icon.className = 'icon ' + (muted ? 'ion-eye' : 'ion-ios-close-outline');
            var label = muteItem.querySelector('span');
            if (label) label.textContent = muted ? unhide : hide;
        }

        var flagItem = menu.querySelector('[data-action="mark_ai"], [data-action="unmark_ai"]');
        if (flagItem) {
            flagItem.dataset.action = flagged ? 'unmark_ai' : 'mark_ai';
            var flagIcon = flagItem.querySelector('i');
            if (flagIcon) flagIcon.className = 'icon ' + (flagged ? 'ion-md-undo' : 'ion-ios-alert-outline');
            var flagLabel = flagItem.querySelector('span');
            if (flagLabel) flagLabel.textContent = flagged ? unflag : flag;
        }
    }

    function send(button, action) {
        // Signed out the menu items are sign-in links, not buttons, so there is
        // nothing to POST. Keep this as a guard rather than an assumption.
        if (button.dataset.signedIn !== 'true') return;

        var payload = 'csrf_token=' + encodeURIComponent(csrf) +
            '&action=' + encodeURIComponent(action) +
            '&ucid=' + encodeURIComponent(button.dataset.ucid || '') +
            '&vid=' + encodeURIComponent(button.dataset.vid || '');

        helpers.xhr('POST', '/feed_ajax', { payload: payload, retries: 3, entity_name: 'card menu action' }, {
            on200: function (response) {
                // Hide actions replace the card. Snapshot the menu before it is
                // relabeled, so Undo brings back "Mark as AI" rather than the
                // already-applied wording.
                if (action === 'mark_ai' || action === 'mute_channel') dismiss(button, action);
                else applyState(button, action);
            },
            onNon200: function (xhr) {
                console.warn('Card menu action failed: ' + xhr.status);
            }
        });
    }

    function postWatched(button) {
        if (button.dataset.signedIn !== 'true') return;
        var cell = button.closest('.pure-u-1');
        var id = button.dataset.vid || '';
        if (!id) return;

        helpers.xhr('POST', '/watch_ajax?action=mark_watched&redirect=false&id=' + encodeURIComponent(id), {
            payload: 'csrf_token=' + encodeURIComponent(csrf)
        }, {
            on200: function () {
                if (cell) cell.classList.add('is-watched-gone');
            },
            onNon200: function (xhr) {
                console.warn('Mark watched failed: ' + xhr.status);
            }
        });
    }

    // Replaces the card with an outline of the same box. The preference is
    // already saved. Undo puts the card back and reverses it. I'm sure asks
    // for a different video in this slot.
    function dismiss(button, action) {
        var cell = button.closest('.pure-u-1');
        if (!cell) return;
        var box = cell.querySelector('.h-box');
        if (!box || box.classList.contains('is-dismissed')) return;

        var height = box.getBoundingClientRect().height;
        cell._original = box.innerHTML;
        cell.dataset.dismissAction = action;
        cell.dataset.dismissVid = button.dataset.vid || '';
        cell.dataset.dismissUcid = button.dataset.ucid || '';
        box.style.minHeight = Math.max(height, 1) + 'px';
        box.classList.add('is-dismissed');
        box.textContent = '';

        var slot = document.createElement('div');
        slot.className = 'dismiss-slot';

        var note = document.createElement('p');
        note.className = 'dismiss-note';
        note.textContent = action === 'mark_ai' ? dismissedAi : dismissedCreator;

        var actions = document.createElement('div');
        actions.className = 'dismiss-actions';

        var undo = document.createElement('button');
        undo.type = 'button';
        undo.className = 'dismiss-undo';
        undo.textContent = undoLabel;

        var sure = document.createElement('button');
        sure.type = 'button';
        sure.className = 'dismiss-sure pure-button pure-button-primary';
        sure.textContent = sureLabel;

        actions.appendChild(undo);
        actions.appendChild(sure);
        slot.appendChild(note);
        slot.appendChild(actions);
        box.appendChild(slot);
    }

    function restoreDismiss(cell) {
        if (!cell || cell._original == null) return;
        var reverse = cell.dataset.dismissAction === 'mark_ai' ? 'unmark_ai' : 'unmute_channel';
        var payload = 'csrf_token=' + encodeURIComponent(csrf) +
            '&action=' + encodeURIComponent(reverse) +
            '&ucid=' + encodeURIComponent(cell.dataset.dismissUcid || '') +
            '&vid=' + encodeURIComponent(cell.dataset.dismissVid || '');
        helpers.xhr('POST', '/feed_ajax', { payload: payload }, {
            on200: function () {},
            onNon200: function () {}
        });

        var box = cell.querySelector('.h-box');
        if (box) {
            box.classList.remove('is-dismissed');
            box.style.minHeight = '';
            box.innerHTML = cell._original;
        }
        cell._original = null;
        delete cell.dataset.dismissAction;
        delete cell.dataset.dismissVid;
        delete cell.dataset.dismissUcid;
    }

    function fillDismiss(button) {
        var cell = button.closest('.pure-u-1');
        if (!cell || button.disabled) return;
        button.disabled = true;

        var ids = [];
        document.querySelectorAll('.card-menu-button').forEach(function (el) {
            if (el.dataset.vid) ids.push(el.dataset.vid);
        });
        document.querySelectorAll('.pure-u-1').forEach(function (el) {
            if (el.dataset.dismissVid) ids.push(el.dataset.dismissVid);
        });

        var unique = [];
        var seen = {};
        ids.forEach(function (id) {
            if (!id || seen[id] || unique.length >= 80) return;
            seen[id] = true;
            unique.push(id);
        });

        var payload = 'csrf_token=' + encodeURIComponent(csrf) +
            '&action=replace&exclude=' + encodeURIComponent(unique.join(','));
        helpers.xhr('POST', '/feed_ajax', { payload: payload }, {
            on200: function (response) {
                var html = response && response.html;
                if (!html) {
                    button.disabled = false;
                    return;
                }
                var temp = document.createElement('div');
                temp.innerHTML = html;
                var next = temp.firstElementChild;
                if (!next) {
                    button.disabled = false;
                    return;
                }
                cell.replaceWith(next);
            },
            onNon200: function () {
                button.disabled = false;
            }
        });
    }

    document.addEventListener('click', function (e) {
        var undo = e.target.closest('.dismiss-undo');
        if (undo) {
            e.preventDefault();
            restoreDismiss(undo.closest('.pure-u-1'));
            return;
        }

        var sure = e.target.closest('.dismiss-sure');
        if (sure) {
            e.preventDefault();
            fillDismiss(sure);
            return;
        }

        var item = e.target.closest('.card-menu-item');
        if (item) {
            // Guest rows are links to sign in. Let those navigate. Actions
            // still post and close the menu.
            if (!item.dataset.action) {
                closeAll();
                return;
            }
            var itemButton = item.parentElement && item.parentElement.parentElement
                ? item.parentElement.parentElement.querySelector('.card-menu-button')
                : null;
            e.preventDefault();
            if (itemButton && item.dataset.action === 'mark_watched') postWatched(itemButton);
            else if (itemButton) send(itemButton, item.dataset.action);
            closeAll();
            return;
        }

        var button = e.target.closest('.card-menu-button');
        if (button) {
            toggleMenu(button);
            e.preventDefault();
            return;
        }

        // Anywhere else, or Escape, dismisses the open menu.
        if (openMenu) closeAll();
    });

    document.addEventListener('keydown', function (e) {
        if (e.key !== 'Escape') return;
        closeAll();
    });
})();