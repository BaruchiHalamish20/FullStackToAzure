import { useState } from 'react'

function App() {
  const [result, setResult] = useState(null)
  const [loading, setLoading] = useState(false)
  const [apiKey, setApiKey] = useState('')

  const callApi = async (path) => {
    setLoading(true)
    setResult(null)
    try {
      const headers = {}
      if (apiKey) headers['X-API-Key'] = apiKey
      const res = await fetch(`/api${path}`, { headers })
      const data = await res.json()
      setResult({ status: res.status, data })
    } catch (err) {
      setResult({ status: 'error', data: { error: err.message } })
    }
    setLoading(false)
  }

  return (
    <div className="container">
      <h1>ACA Product Dashboard</h1>
      <p className="subtitle">React frontend &#8594; Python API &#8594; PostgreSQL</p>

      <div className="api-key-section">
        <label htmlFor="apiKey">API Key (if required):</label>
        <input
          id="apiKey"
          type="text"
          value={apiKey}
          onChange={(e) => setApiKey(e.target.value)}
          placeholder="Leave empty if API key auth is disabled"
        />
      </div>

      <div className="buttons">
        <button onClick={() => callApi('/health')} className="btn btn-green">
          Health Check
        </button>
        <button onClick={() => callApi('/init')} className="btn btn-blue">
          Init Database
        </button>
        <button onClick={() => callApi('/products')} className="btn btn-purple">
          Get Products
        </button>
      </div>

      <div className="result-panel">
        <h3>Response</h3>
        {loading && <p className="loading">Loading...</p>}
        {result && (
          <>
            <div className={`status-badge ${result.status === 200 ? 'ok' : 'error'}`}>
              HTTP {result.status}
            </div>
            {Array.isArray(result.data) ? (
              <>
                <p className="record-count">{result.data.length} record{result.data.length !== 1 ? 's' : ''}</p>
                <table className="data-table">
                  <thead>
                    <tr>
                      {result.data.length > 0 && Object.keys(result.data[0]).map(key => (
                        <th key={key}>{key}</th>
                      ))}
                    </tr>
                  </thead>
                  <tbody>
                    {result.data.map((row, i) => (
                      <tr key={i}>
                        {Object.values(row).map((val, j) => (
                          <td key={j}>{String(val)}</td>
                        ))}
                      </tr>
                    ))}
                  </tbody>
                </table>
              </>
            ) : (
              <pre>{JSON.stringify(result.data, null, 2)}</pre>
            )}
          </>
        )}
        {!loading && !result && <p className="placeholder">Click a button to call the API</p>}
      </div>
    </div>
  )
}

export default App
