// ShortDemo.md — Token.sol Quick Walkthrough


// 1. Setup & Deploy
const accounts = await web3.eth.getAccounts();
const token = await (artifacts.require("Token")).new();

// 2. Mint & Transfer (1:1 ETH Peg)
await token.mint({ from: accounts[0], value: "100" }); // Alice mints 100
await token.transfer(accounts[1], 40, { from: accounts[0] }); // Alice -> Bob (40)
console.log("Holders:", (await token.getNumTokenHolders()).toString()); // 2

// 3. Proportional Dividends
await token.recordDividend({ from: accounts[2], value: "1000" });
console.log("Alice Div:", (await token.getWithdrawableDividend(accounts[0])).toString()); // 600
console.log("Bob Div:", (await token.getWithdrawableDividend(accounts[1])).toString());   // 400

// 4. Burn & Withdraw
await token.burn(accounts[0], { from: accounts[0] }); // Alice burns all (60)
await token.withdrawDividend(accounts[0], { from: accounts[0] }); // Gets 600 ETH
console.log("Contract ETH:", await web3.eth.getBalance(token.address)); // 400 (Bob's)

