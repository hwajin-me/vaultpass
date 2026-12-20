// Shows what reached each box (a password by its length only), for the XCUITest to read.
document.addEventListener('input', () => {
    const parts = [...document.querySelectorAll('input')].filter(i => i.value).map(i =>
        (i.name || i.id) + '=' + (i.type === 'password' ? 'len' + i.value.length : i.value));
    document.getElementById('status').textContent = 'filled: ' + parts.join(' ');
}, true);
